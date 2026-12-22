import Foundation
import CryptoKit
import CommonCrypto
import Security

/// Con qué se abre una copia cifrada.
enum Secret {
    case password(String)
    case recoveryKey(String)
}

/// Clave de recuperación: 160 bits aleatorios en base32 (Crockford), p. ej. `7K3M-Q9XA-…` (8 grupos de 4).
/// Se enseña una sola vez al crearla; permite abrir las copias aunque se pierda la contraseña.
enum RecoveryKey {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 20)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess, "sin generador aleatorio")
        var out = ""
        var buffer = 0, bits = 0
        for b in bytes {
            buffer = (buffer << 8) | Int(b)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
        }
        return stride(from: 0, to: out.count, by: 4).map { i in
            String(out[out.index(out.startIndex, offsetBy: i)..<out.index(out.startIndex, offsetBy: i + 4)])
        }.joined(separator: "-")
    }

    /// Normaliza lo que el usuario teclea (minúsculas, guiones, espacios, O/I/L) y devuelve los 20 bytes.
    static func bytes(from text: String) -> Data? {
        let cleaned = text.uppercased().filter { $0.isLetter || $0.isNumber }
            .map { c -> Character in
                switch c { case "O": "0"; case "I", "L": "1"; default: c }
            }
        guard cleaned.count == 32 else { return nil }
        var out = Data()
        var buffer = 0, bits = 0
        for c in cleaned {
            guard let v = alphabet.firstIndex(of: c) else { return nil }
            buffer = (buffer << 5) | v
            bits += 5
            if bits >= 8 {
                out.append(UInt8((buffer >> (bits - 8)) & 0xFF))
                bits -= 8
            }
        }
        return out.count == 20 ? out : nil
    }
}

/// Formato .enc (v2): "RSPLD2" | iteraciones(4, BE) | salPw(16) | claveEnvueltaPw(60) | salRec(16)
/// | claveEnvueltaRec(60) | prefijo nonce(8), seguido de bloques: longitud(4, BE) | AES-GCM(texto + tag).
///
/// Cada archivo usa una clave aleatoria K. K va guardada dos veces: cifrada con la clave derivada de la
/// contraseña (PBKDF2) y con la derivada de la clave de recuperación (HKDF). Cualquiera de las dos abre la copia.
/// Cada bloque autentica la cabecera y si es el último, así que un archivo truncado no descifra.
enum Crypto {
    static let magic = Data("RSPLD2".utf8)
    static let chunkSize = 4 * 1024 * 1024
    static let defaultIterations: UInt32 = 600_000
    static let wrappedLength = 60   // nonce(12) + clave(32) + tag(16)
    static let headerLength = 6 + 4 + 16 + wrappedLength + 16 + wrappedLength + 8

    enum CryptoError: LocalizedError {
        case badFormat, notEncrypted, wrongPassword, wrongRecoveryKey, invalidRecoveryKey, keyDerivation, io(String)
        var errorDescription: String? {
            switch self {
            case .notEncrypted: "Este backup no está cifrado. Ábrelo directamente, no hace falta contraseña."
            case .badFormat: "El archivo no es un backup cifrado de Respaldo"
            case .wrongPassword: "Contraseña incorrecta o archivo dañado"
            case .wrongRecoveryKey: "Clave de recuperación incorrecta o archivo dañado"
            case .invalidRecoveryKey: "La clave de recuperación no tiene el formato correcto (32 letras y números)"
            case .keyDerivation: "No se pudo derivar la clave"
            case .io(let m): m
            }
        }
    }

    /// Tipo de archivo según su cabecera: así sabemos si pedir contraseña antes de pedirla.
    enum FileKind { case encrypted, plainArchive, unknown }

    static func kind(of url: URL) -> FileKind {
        guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: 6) else { return .unknown }
        try? h.close()
        if head == magic { return .encrypted }
        if head.starts(with: [0x50, 0x4B]) { return .plainArchive }                   // zip de las primeras versiones: "PK"
        if head.starts(with: [0x28, 0xB5, 0x2F, 0xFD]) { return .plainArchive }       // marco zstd
        return .unknown
    }

    // MARK: Claves

    static func passwordKey(_ password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        var key = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { raw -> Int32 in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                raw.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &key, key.count)
        }
        guard status == kCCSuccess else { throw CryptoError.keyDerivation }
        return SymmetricKey(data: key)
    }

    static func recoveryWrapKey(_ bytes: Data, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: bytes), salt: salt,
                               info: Data("respaldo-recovery-v1".utf8), outputByteCount: 32)
    }

    fileprivate static func random(_ n: Int) throws -> Data {
        var d = Data(count: n)
        guard d.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }) == errSecSuccess
        else { throw CryptoError.io("Sin aleatoriedad del sistema") }
        return d
    }

    fileprivate static func be32(_ v: UInt32) -> Data {
        withUnsafeBytes(of: v.bigEndian) { Data($0) }
    }

    private static func readBE32(_ d: Data) -> UInt32 {
        d.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    fileprivate static func nonce(prefix: Data, counter: UInt32) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: prefix + be32(counter))
    }

    fileprivate static func wrap(_ fileKey: Data, with key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(fileKey, using: key, authenticating: magic).combined,
              combined.count == wrappedLength else { throw CryptoError.keyDerivation }
        return combined
    }

    // MARK: Cifrar

    /// Cifrador por flujo: se le van pasando datos y escribe bloques de 4 MB cifrados, sin guardar el original.
    /// Retiene siempre el último trozo para poder marcarlo como "último" (así un archivo truncado no descifra).
    final class StreamEncryptor {
        private let writer: FileHandle
        private let fileKey: SymmetricKey
        private let prefix: Data
        private let header: Data
        private var buffer = Data()
        private var counter: UInt32 = 0

        /// Con `recoveryKey` nil, la segunda copia de la clave es ruido aleatorio y no abre nada.
        init(output: URL, password: String, recoveryKey: String? = nil) throws {
            let fileKeyData = try Crypto.random(32)
            fileKey = SymmetricKey(data: fileKeyData)
            let saltPw = try Crypto.random(16), saltRec = try Crypto.random(16)
            prefix = try Crypto.random(8)
            let wrapPw = try Crypto.wrap(fileKeyData, with: Crypto.passwordKey(password, salt: saltPw, iterations: Crypto.defaultIterations))
            let wrapRec: Data
            if let recoveryKey {
                guard let rb = RecoveryKey.bytes(from: recoveryKey) else { throw CryptoError.invalidRecoveryKey }
                wrapRec = try Crypto.wrap(fileKeyData, with: Crypto.recoveryWrapKey(rb, salt: saltRec))
            } else {
                wrapRec = try Crypto.random(Crypto.wrappedLength)
            }
            header = Crypto.magic + Crypto.be32(Crypto.defaultIterations) + saltPw + wrapPw + saltRec + wrapRec + prefix
            FileManager.default.createFile(atPath: output.path, contents: nil)
            writer = try FileHandle(forWritingTo: output)
            try writer.write(contentsOf: header)
        }

        func write(_ data: Data) throws {
            buffer.append(data)
            // Solo se sella un bloque si queda al menos 1 byte detrás: el último se sella en finish().
            while buffer.count > Crypto.chunkSize {
                try seal(buffer.prefix(Crypto.chunkSize), isLast: false)
                buffer.removeSubrange(buffer.startIndex..<buffer.startIndex + Crypto.chunkSize)
            }
        }

        func finish() throws {
            try seal(buffer, isLast: true)
            buffer = Data()
            try writer.synchronize()
            try writer.close()
        }

        func abort() { try? writer.close() }

        private func seal(_ plain: Data, isLast: Bool) throws {
            let box = try AES.GCM.seal(plain, using: fileKey,
                                       nonce: Crypto.nonce(prefix: prefix, counter: counter),
                                       authenticating: header + Data([isLast ? 1 : 0]))
            let sealed = box.ciphertext + box.tag
            try writer.write(contentsOf: Crypto.be32(UInt32(sealed.count)) + sealed)
            counter += 1
        }
    }

    static func encrypt(input: URL, output: URL, password: String, recoveryKey: String? = nil) throws {
        let enc = try StreamEncryptor(output: output, password: password, recoveryKey: recoveryKey)
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        do {
            while let data = try reader.read(upToCount: chunkSize), !data.isEmpty { try enc.write(data) }
            try enc.finish()
        } catch {
            enc.abort()
            throw error
        }
    }

    // MARK: Descifrar

    /// Abre la clave del archivo con la contraseña o la clave de recuperación.
    private static func unlock(header: Data, secret: Secret) throws -> (SymmetricKey, Data) {
        let iterations = readBE32(header.subdata(in: 6..<10))
        let saltPw = header.subdata(in: 10..<26)
        let wrapPw = header.subdata(in: 26..<(26 + wrappedLength))
        let saltRec = header.subdata(in: (26 + wrappedLength)..<(42 + wrappedLength))
        let wrapRec = header.subdata(in: (42 + wrappedLength)..<(42 + 2 * wrappedLength))
        let prefix = header.subdata(in: (42 + 2 * wrappedLength)..<headerLength)
        do {
            switch secret {
            case .password(let p):
                let wk = try passwordKey(p, salt: saltPw, iterations: iterations)
                return (SymmetricKey(data: try AES.GCM.open(AES.GCM.SealedBox(combined: wrapPw), using: wk, authenticating: magic)), prefix)
            case .recoveryKey(let r):
                guard let rb = RecoveryKey.bytes(from: r) else { throw CryptoError.invalidRecoveryKey }
                let wk = recoveryWrapKey(rb, salt: saltRec)
                return (SymmetricKey(data: try AES.GCM.open(AES.GCM.SealedBox(combined: wrapRec), using: wk, authenticating: magic)), prefix)
            }
        } catch let e as CryptoError {
            throw e
        } catch {
            if case .recoveryKey = secret { throw CryptoError.wrongRecoveryKey }
            throw CryptoError.wrongPassword
        }
    }

    /// ¿Abre esta contraseña o clave el archivo? Solo mira la cabecera: no lee los datos.
    static func canUnlock(input: URL, secret: Secret) throws -> Bool {
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        guard let header = try reader.read(upToCount: headerLength), header.count == headerLength,
              header.prefix(6) == magic else { throw CryptoError.badFormat }
        do { _ = try unlock(header: header, secret: secret); return true } catch { return false }
    }

    /// Descifra en bloques y entrega cada trozo a `sink`. No toca el disco por sí misma.
    static func decryptStream(input: URL, secret: Secret, sink: (Data) throws -> Void) throws {
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        guard let header = try reader.read(upToCount: headerLength), header.count >= 2 else { throw CryptoError.badFormat }
        if header.starts(with: [0x50, 0x4B]) || header.starts(with: [0x28, 0xB5, 0x2F, 0xFD]) { throw CryptoError.notEncrypted }   // zip antiguo o zstd
        guard header.count == headerLength, header.prefix(6) == magic else { throw CryptoError.badFormat }

        let (fileKey, prefix) = try unlock(header: header, secret: secret)

        var counter: UInt32 = 0
        guard let first = try reader.read(upToCount: 4), first.count == 4 else { throw CryptoError.badFormat }
        var length = Int(readBE32(first))
        while true {
            guard length >= 16, length <= chunkSize + 16,
                  let sealed = try reader.read(upToCount: length), sealed.count == length
            else { throw CryptoError.badFormat }
            let nextLen = try reader.read(upToCount: 4) ?? Data()
            let isLast = nextLen.isEmpty
            let box = try AES.GCM.SealedBox(nonce: nonce(prefix: prefix, counter: counter),
                                            ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            let plain: Data
            do {
                plain = try AES.GCM.open(box, using: fileKey, authenticating: header + Data([isLast ? 1 : 0]))
            } catch { throw CryptoError.badFormat }   // la clave era correcta: lo que falla es el archivo (truncado o dañado)
            try sink(plain)
            if isLast { break }
            guard nextLen.count == 4 else { throw CryptoError.badFormat }
            length = Int(readBE32(nextLen))
            counter += 1
        }
    }

    /// Descifra a un temporal propio y solo coloca el resultado en `output` si todo fue bien.
    static func decrypt(input: URL, output: URL, secret: Secret) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("respaldo-dec-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let tmp = work.appendingPathComponent("out")
        fm.createFile(atPath: tmp.path, contents: nil)
        let writer = try FileHandle(forWritingTo: tmp)
        do {
            try decryptStream(input: input, secret: secret) { try writer.write(contentsOf: $0) }
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }
        try fm.moveItem(at: tmp, to: output)
    }

    static func decrypt(input: URL, output: URL, password: String) throws {
        try decrypt(input: input, output: output, secret: .password(password))
    }

    static func sha256(of url: URL) throws -> SHA256.Digest {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var hasher = SHA256()
        while let data = try reader.read(upToCount: chunkSize), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize()
    }

    /// Descifra el archivo entero por bloques y comprueba que coincide con el original.
    static func verify(encrypted: URL, secret: Secret, matches expected: SHA256.Digest) throws -> Bool {
        var hasher = SHA256()
        try decryptStream(input: encrypted, secret: secret) { hasher.update(data: $0) }
        return hasher.finalize() == expected
    }

    static func verify(encrypted: URL, password: String, matches expected: SHA256.Digest) throws -> Bool {
        try verify(encrypted: encrypted, secret: .password(password), matches: expected)
    }
}

enum Keychain {
    private static let service = "com.cerebro.respaldo"
    static let passwordAccount = "encryption-password"
    static let recoveryAccount = "recovery-key"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String = passwordAccount) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// ¿Existe el elemento? Pide solo los atributos, no el secreto: macOS no pregunta nada por esto.
    static func exists(_ account: String = passwordAccount) -> Bool {
        var q = query(account)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    @discardableResult
    static func set(_ value: String, account: String = passwordAccount) -> Bool {
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ account: String = passwordAccount) { SecItemDelete(query(account) as CFDictionary) }
}
