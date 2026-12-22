import Foundation

/// Leer una copia (`.tar.zst`, con o sin cifrar) como un flujo: descifrar → descomprimir → tar. Todo por tubería, sin
/// escribir nunca el contenido en claro en disco.
enum ArchiveIO {
    /// Trozos del archivo tal como están guardados (ya descifrados, si lo estaban).
    static func forEachChunk(of file: URL, secret: Secret?, _ body: (Data) throws -> Void) throws {
        if let secret {
            try Crypto.decryptStream(input: file, secret: secret, sink: body)
            return
        }
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { try body(chunk) }
    }

    /// Pasa el contenido de la copia por `reader`. `observe` ve los bytes comprimidos (para comprobar su huella) y
    /// `stopWhen` permite parar antes de tiempo cuando ya se tiene todo lo que se buscaba.
    /// Devuelve true si se leyó hasta el final (y por tanto zstd comprobó su suma de control).
    @discardableResult
    static func decodeTar(file: URL, secret: Secret?, into reader: TarReader, observe: (Data) -> Void = { _ in },
                          stopWhen: () -> Bool = { false }, cancelled: () -> Bool = { false }) throws -> Bool {
        struct Stop: Error {}
        let dec = try Zstd.Decompressor()
        do {
            try forEachChunk(of: file, secret: secret) { chunk in
                if cancelled() { throw CancellationError() }
                observe(chunk)
                try dec.write(chunk) { try reader.feed($0) }
                if stopWhen() { throw Stop() }
            }
        } catch is Stop {
            try reader.finish(allowIncomplete: true)
            return false
        }
        try dec.finish()
        try reader.finish()
        return true
    }
}
