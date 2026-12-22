import Foundation
import CryptoKit

/// Formato tar (ustar con extensiones pax para nombres largos o no ASCII y archivos de más de 8 GB). Se escribe aquí y
/// no con `bsdtar` porque así se controla cada archivo: se calcula su SHA-256 mientras se lee, se sabe con certeza
/// qué no se pudo leer o cambió durante la copia, y los enlaces duros se guardan como archivos independientes
/// (si no, restaurar solo uno de los dos fallaría).
enum Tar {
    static let block = 512

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    struct TarError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

// MARK: - Escritura

final class TarWriter {
    typealias Sink = (Data) throws -> Void

    enum Added {
        case added(sha256: String)
        /// No se pudo abrir o no es un archivo normal: no se escribió nada.
        case unreadable
        /// Cambió mientras se leía (o falló la lectura): el archivo se completa con ceros para no romper el tar, pero NO es fiable.
        case unreliable
    }

    private let sink: Sink
    private let chunk = 1 << 20
    private let buffer: UnsafeMutableRawPointer

    /// Bytes de datos de archivo escritos (para el progreso).
    private(set) var bytesWritten: Int64 = 0

    init(sink: @escaping Sink) {
        self.sink = sink
        buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
    }

    deinit { buffer.deallocate() }

    /// Añade `url` con el nombre `name` dentro del tar. No sigue enlaces simbólicos ni abre tuberías.
    func add(path: String, name: String, control: RunControl, onBytes: (Int64) -> Void = { _ in }) throws -> Added {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .unreadable }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return .unreadable }
        // Fuera el modo no bloqueante: ya está abierto y es un archivo normal.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)

        let size = Int64(st.st_size)
        try sink(Self.header(name: name, size: size, mode: UInt32(st.st_mode & 0o7777), uid: UInt32(st.st_uid),
                             gid: UInt32(st.st_gid), mtime: Int64(st.st_mtimespec.tv_sec)))

        var hasher = SHA256()
        var left = size
        var reliable = true
        while left > 0 {
            if control.isCancelled { throw CancellationError() }
            let want = Int(min(Int64(chunk), left))
            let n = read(fd, buffer, want)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { reliable = false; break }      // el archivo se encogió o falló la lectura
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            try sink(Data(bytes: buffer, count: n))
            left -= Int64(n)
            bytesWritten += Int64(n)
            onBytes(Int64(n))
        }
        if left > 0 {                                  // completar con ceros: la entrada tiene que tener el tamaño de su cabecera
            try writeZeros(left)
            bytesWritten += left
            onBytes(left)
        }
        try writeZeros(Int64((Tar.block - Int(size % Int64(Tar.block))) % Tar.block))

        var after = stat()
        if fstat(fd, &after) != 0 || Int64(after.st_size) != size
            || after.st_mtimespec.tv_sec != st.st_mtimespec.tv_sec || after.st_mtimespec.tv_nsec != st.st_mtimespec.tv_nsec {
            reliable = false
        }
        return reliable ? .added(sha256: Tar.hex(hasher.finalize())) : .unreliable
    }

    /// Dos bloques vacíos: final de archivo tar.
    func finish() throws { try writeZeros(Int64(Tar.block * 2)) }

    private func writeZeros(_ count: Int64) throws {
        var left = count
        while left > 0 {
            let n = Int(min(left, 1 << 16))
            try sink(Data(count: n))
            left -= Int64(n)
        }
    }

    // MARK: Cabeceras

    private static func octal(_ value: UInt64, _ width: Int) -> [UInt8] {
        Array((String(value, radix: 8).leftPad(width - 1) + "\0").utf8)
    }

    private static func put(_ field: [UInt8], at offset: Int, in header: inout [UInt8]) {
        header.replaceSubrange(offset..<offset + field.count, with: field)
    }

    private static func rawHeader(name: [UInt8], size: UInt64, mode: UInt32, uid: UInt32, gid: UInt32, mtime: Int64, type: UInt8) -> Data {
        var h = [UInt8](repeating: 0, count: Tar.block)
        put(Array(name.prefix(100)), at: 0, in: &h)
        put(octal(UInt64(mode), 8), at: 100, in: &h)
        put(octal(UInt64(min(uid, 0o7777777)), 8), at: 108, in: &h)
        put(octal(UInt64(min(gid, 0o7777777)), 8), at: 116, in: &h)
        put(octal(min(size, 0o77777777777), 12), at: 124, in: &h)
        put(octal(UInt64(max(0, min(mtime, 0o77777777777))), 12), at: 136, in: &h)
        h[156] = type
        put(Array("ustar\0".utf8), at: 257, in: &h)
        put(Array("00".utf8), at: 263, in: &h)
        // Suma de control: la propia casilla cuenta como espacios.
        put(Array(repeating: 0x20, count: 8), at: 148, in: &h)
        let sum = h.reduce(0) { $0 + Int($1) }
        put(Array((String(sum, radix: 8).leftPad(6) + "\0 ").utf8), at: 148, in: &h)
        return Data(h)
    }

    private static func paxRecord(_ key: String, _ value: String) -> [UInt8] {
        let body = Array(" \(key)=\(value)\n".utf8)
        var len = body.count + 1
        while String(len).utf8.count + body.count != len { len = String(len).utf8.count + body.count }
        return Array(String(len).utf8) + body
    }

    /// Cabecera de un archivo normal; con registro pax delante si el nombre no cabe en ustar o no es ASCII, o si pesa 8 GB o más.
    static func header(name: String, size: Int64, mode: UInt32, uid: UInt32, gid: UInt32, mtime: Int64) -> Data {
        var pax: [UInt8] = []
        let bytes = Array(name.utf8)
        if bytes.count > 100 || bytes.contains(where: { $0 >= 0x80 || $0 == 0 }) { pax += paxRecord("path", name) }
        if size > 0o77777777777 { pax += paxRecord("size", String(size)) }
        if uid > 0o7777777 { pax += paxRecord("uid", String(uid)) }
        if gid > 0o7777777 { pax += paxRecord("gid", String(gid)) }
        if mtime < 0 || mtime > 0o77777777777 { pax += paxRecord("mtime", String(mtime)) }

        var out = Data()
        if !pax.isEmpty {
            let label = Array(("PaxHeader/" + String(String(decoding: bytes.filter { $0 > 0x20 && $0 < 0x7f }, as: UTF8.self).suffix(60))).utf8)
            out += rawHeader(name: label, size: UInt64(pax.count), mode: 0o644, uid: 0, gid: 0, mtime: 0, type: UInt8(ascii: "x"))
            out += Data(pax)
            out += Data(count: (Tar.block - pax.count % Tar.block) % Tar.block)
        }
        let plain = bytes.map { $0 >= 0x80 || $0 == 0 ? UInt8(ascii: "_") : $0 }
        out += rawHeader(name: plain, size: UInt64(max(0, size)), mode: mode, uid: uid, gid: gid, mtime: mtime, type: UInt8(ascii: "0"))
        return out
    }
}

private extension String {
    func leftPad(_ width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}

// MARK: - Lectura y filtrado

/// Lee un tar que le llega a trozos. Sirve para tres cosas a la vez: listar y sumar (verificar una copia), calcular el
/// SHA-256 de cada archivo y, si se le da `emit`, dejar pasar solo los archivos elegidos (para restaurar sin descomprimir
/// el resto en disco). Es estricto: una cabecera dañada o un final que falta es un error.
final class TarReader {
    struct Entry {
        let name: String
        let size: Int64
        let type: UInt8
        /// Solo para archivos normales y si se pidió.
        let sha256: String?
    }

    typealias Emit = (Data) throws -> Void

    private let include: ((String) -> Bool)?
    private let emit: Emit?
    private let wantHashes: Bool
    private let onEntry: (Entry) -> Void

    private enum State { case header, extra(remaining: Int, pad: Int, type: UInt8), data(remaining: Int64, pad: Int), end }
    private var state = State.header
    private var buf = Data()
    private var zeroBlocks = 0

    // Lo que viene delante de la cabecera real (registros pax y nombres largos GNU).
    private var pendingRaw = Data()
    private var extBytes = Data()
    private var paxPath: String?, paxSize: Int64?, gnuLong: String?
    private var current: (name: String, size: Int64, type: UInt8, included: Bool)?
    private var hasher = SHA256()

    private static let maxExtra = 1 << 20

    init(wantHashes: Bool = false, include: ((String) -> Bool)? = nil, emit: Emit? = nil, onEntry: @escaping (Entry) -> Void = { _ in }) {
        self.wantHashes = wantHashes
        self.include = include
        self.emit = emit
        self.onEntry = onEntry
    }

    func feed(_ data: Data) throws {
        buf.append(data)
        var pos = 0
        defer { buf = pos >= buf.count ? Data() : Data(buf[(buf.startIndex + pos)...]) }
        while true {
            switch state {
            case .end:
                pos = buf.count
                return
            case .header:
                guard buf.count - pos >= Tar.block else { return }
                let h = [UInt8](buf[(buf.startIndex + pos)..<(buf.startIndex + pos + Tar.block)])
                pos += Tar.block
                try header(h)
            case .extra(let remaining, let pad, let type):
                let n = min(remaining, buf.count - pos)
                if n > 0 { extBytes.append(buf[(buf.startIndex + pos)..<(buf.startIndex + pos + n)]); pos += n }
                if n < remaining { state = .extra(remaining: remaining - n, pad: pad, type: type); return }
                guard buf.count - pos >= pad else { state = .extra(remaining: 0, pad: pad, type: type); return }
                if emit != nil { pendingRaw.append(extBytes); pendingRaw.append(buf[(buf.startIndex + pos)..<(buf.startIndex + pos + pad)]) }
                pos += pad
                try finishExtra(type)
                state = .header
            case .data(let remaining, let pad):
                if remaining > 0 {
                    let n = Int(min(Int64(buf.count - pos), remaining))
                    if n == 0 { return }
                    let slice = buf[(buf.startIndex + pos)..<(buf.startIndex + pos + n)]
                    if wantHashes && (emit == nil || current?.included == true) { hasher.update(data: slice) }
                    if let emit, current?.included == true { try emit(Data(slice)) }
                    pos += n
                    state = .data(remaining: remaining - Int64(n), pad: pad)
                    continue
                }
                guard buf.count - pos >= pad else { return }
                if let emit, current?.included == true, pad > 0 { try emit(Data(buf[(buf.startIndex + pos)..<(buf.startIndex + pos + pad)])) }
                pos += pad
                completeEntry()
                state = .header
            }
        }
    }

    /// Hay que llamarlo al acabar el flujo. Falla si el tar está cortado.
    /// Con `allowIncomplete` (parada voluntaria) no exige haber llegado al final; el tar de salida se cierra igualmente.
    func finish(allowIncomplete: Bool = false) throws {
        if !allowIncomplete {
            guard case .end = state else { throw Tar.TarError("el archivo tar está incompleto") }
        }
        if let emit { try emit(Data(count: Tar.block * 2)) }
    }

    // MARK: Cabeceras

    private func header(_ h: [UInt8]) throws {
        if h.allSatisfy({ $0 == 0 }) {
            zeroBlocks += 1
            if zeroBlocks >= 2 { state = .end }
            return
        }
        zeroBlocks = 0
        // Suma de control.
        var sum = 0
        for (i, b) in h.enumerated() { sum += (148..<156).contains(i) ? 0x20 : Int(b) }
        guard let stored = Self.number(Array(h[148..<156])), stored == Int64(sum) else { throw Tar.TarError("cabecera de tar dañada") }
        guard let size0 = Self.number(Array(h[124..<136])), size0 >= 0 else { throw Tar.TarError("tamaño de tar no válido") }
        let type = h[156] == 0 ? UInt8(ascii: "0") : h[156]

        if type == UInt8(ascii: "x") || type == UInt8(ascii: "g") || type == UInt8(ascii: "L") || type == UInt8(ascii: "K") {
            guard size0 <= Self.maxExtra else { throw Tar.TarError("cabecera extendida demasiado grande") }
            extBytes = Data()
            if emit != nil {
                guard pendingRaw.count < 4 * Self.maxExtra else { throw Tar.TarError("demasiadas cabeceras extendidas seguidas") }
                pendingRaw.append(contentsOf: h)
            }
            let n = Int(size0)
            state = .extra(remaining: n, pad: (Tar.block - n % Tar.block) % Tar.block, type: type)
            return
        }

        var name: String
        if let p = paxPath { name = p }
        else if let g = gnuLong { name = g }
        else {
            name = Self.string(Array(h[0..<100]))
            let prefix = h[257..<262] == ArraySlice("ustar".utf8) ? Self.string(Array(h[345..<500])) : ""
            if !prefix.isEmpty { name = prefix + "/" + name }
        }
        while name.hasPrefix("./") { name.removeFirst(2) }
        let size = paxSize ?? size0
        guard size >= 0 else { throw Tar.TarError("tamaño de tar no válido") }
        let hasData = type == UInt8(ascii: "0") || type == UInt8(ascii: "7")
        let dataSize = hasData ? size : 0
        paxPath = nil; paxSize = nil; gnuLong = nil

        let included = emit != nil && (include?(name) ?? true)
        // Lo que se va a extraer tiene que ser un archivo normal: un enlace o un dispositivo con el nombre de un archivo
        // pedido no es una copia válida de él.
        if included && !hasData { throw Tar.TarError("la entrada «\(name)» no es un archivo normal") }
        current = (name, dataSize, type, included)
        if let emit, included {
            try emit(pendingRaw)
            try emit(Data(h))
        }
        pendingRaw = Data()
        hasher = SHA256()
        state = .data(remaining: dataSize, pad: hasData ? Int((Int64(Tar.block) - dataSize % Int64(Tar.block)) % Int64(Tar.block)) : 0)
    }

    private func completeEntry() {
        guard let c = current else { return }
        let regular = c.type == UInt8(ascii: "0") || c.type == UInt8(ascii: "7")
        onEntry(Entry(name: c.name, size: c.size, type: c.type, sha256: wantHashes && regular && (emit == nil || c.included) ? Tar.hex(hasher.finalize()) : nil))
        current = nil
    }

    private func finishExtra(_ type: UInt8) throws {
        switch type {
        case UInt8(ascii: "L"):
            gnuLong = Self.string(Array(extBytes))
        case UInt8(ascii: "x"):
            var i = extBytes.startIndex
            while i < extBytes.endIndex {
                guard let space = extBytes[i...].firstIndex(of: 0x20),
                      let len = Int(String(decoding: extBytes[i..<space], as: UTF8.self)),
                      len > space - i + 1, len <= extBytes.endIndex - i
                else { throw Tar.TarError("registro pax no válido") }
                var rec = extBytes[(space + 1)..<(i + len)]
                if rec.last == 0x0A { rec = rec.dropLast() }
                if let eq = rec.firstIndex(of: UInt8(ascii: "=")) {
                    let key = String(decoding: rec[rec.startIndex..<eq], as: UTF8.self)
                    let value = String(decoding: rec[(eq + 1)...], as: UTF8.self)
                    if key == "path" { paxPath = value }
                    else if key == "size" { paxSize = Int64(value) }
                }
                i += len
            }
        default: break      // 'g' (global) y 'K' (destino de enlace) no afectan al nombre
        }
    }

    // MARK: Campos

    private static func string(_ bytes: [UInt8]) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Octal con relleno, o base 256 si el primer byte tiene el bit alto.
    private static func number(_ bytes: [UInt8]) -> Int64? {
        if let first = bytes.first, first & 0x80 != 0 {
            var v: Int64 = Int64(first & 0x7f)
            for b in bytes.dropFirst() {
                guard v <= Int64.max >> 8 else { return nil }
                v = v << 8 | Int64(b)
            }
            return v
        }
        let text = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? 0 : Int64(text, radix: 8)
    }
}
