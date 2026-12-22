import Foundation
import CZstd

/// Compresión zstd en proceso, por flujo: se le van pasando datos y devuelve los comprimidos. Cada copia es UN solo
/// marco con suma de control, así que un byte alterado o un corte se detectan al descomprimir.
enum Zstd {
    struct ZstdError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
        init(code: Int) { message = String(cString: ZSTD_getErrorName(code)) }
    }

    /// Ventana de 128 MB: encuentra repeticiones lejanas (el mismo vídeo en dos proyectos) sin coste de tiempo apreciable.
    static let windowLog: Int32 = 27

    /// Niveles: el 10 comprime casi como el 19 en una fracción del tiempo; el 19 exprime unos MB más a cambio de mucho tiempo.
    enum Level: Int, Codable, CaseIterable, Identifiable {
        case balanced = 10, maximum = 19
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .balanced: "Equilibrada"
            case .maximum: "Máxima (más lenta)"
            }
        }
    }

    /// Cabecera de todo marco zstd: sirve para distinguir un manifiesto comprimido de uno en JSON plano.
    static func isFrame(_ data: Data) -> Bool { data.starts(with: [0x28, 0xB5, 0x2F, 0xFD]) }

    /// Para datos que caben en memoria (manifiestos). Las copias van por flujo con `Compressor`.
    static func compress(_ data: Data, level: Level = .balanced) throws -> Data {
        let c = try Compressor(level: Int32(level.rawValue), workers: 1)
        var result = Data()
        try c.write(data) { result.append($0) }
        try c.finish { result.append($0) }
        return result
    }

    static func decompress(_ data: Data) throws -> Data {
        let d = try Decompressor()
        var result = Data()
        try d.write(data) { result.append($0) }
        try d.finish()
        return result
    }

    final class Compressor {
        private let ctx: OpaquePointer
        private let out: UnsafeMutableRawPointer
        private let outSize = ZSTD_CStreamOutSize()

        init(level: Int32 = Int32(Level.balanced.rawValue), workers: Int32 = Compressor.defaultWorkers) throws {
            guard let c = ZSTD_createCCtx() else { throw ZstdError("sin memoria para comprimir") }
            ctx = c
            out = UnsafeMutableRawPointer.allocate(byteCount: outSize, alignment: 16)
            func set(_ p: ZSTD_cParameter, _ v: Int32) throws {
                let r = ZSTD_CCtx_setParameter(c, p, v)
                if ZSTD_isError(r) != 0 { throw ZstdError(code: r) }
            }
            do {
                try set(ZSTD_c_compressionLevel, level)
                try set(ZSTD_c_checksumFlag, 1)
                try set(ZSTD_c_windowLog, Zstd.windowLog)
                try set(ZSTD_c_enableLongDistanceMatching, 1)
                try set(ZSTD_c_nbWorkers, workers)
            } catch {
                ZSTD_freeCCtx(c)
                out.deallocate()
                throw error
            }
        }

        deinit {
            ZSTD_freeCCtx(ctx)
            out.deallocate()
        }

        /// En segundo plano la app no debe acaparar el Mac: la mitad de los núcleos, entre 1 y 4.
        static var defaultWorkers: Int32 { Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))) }

        func write(_ data: Data, sink: (Data) throws -> Void) throws {
            try run(data, mode: ZSTD_e_continue, sink: sink)
        }

        func finish(sink: (Data) throws -> Void) throws {
            try run(Data(), mode: ZSTD_e_end, sink: sink)
        }

        private func run(_ data: Data, mode: ZSTD_EndDirective, sink: (Data) throws -> Void) throws {
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
                while true {
                    var output = ZSTD_outBuffer(dst: out, size: outSize, pos: 0)
                    let remaining = ZSTD_compressStream2(ctx, &output, &input, mode)
                    if ZSTD_isError(remaining) != 0 { throw ZstdError(code: remaining) }
                    if output.pos > 0 { try sink(Data(bytes: out, count: output.pos)) }
                    if mode == ZSTD_e_end { if remaining == 0 { return } }
                    else if input.pos == input.size && output.pos < outSize { return }
                }
            }
        }
    }

    final class Decompressor {
        private let ctx: OpaquePointer
        private let out: UnsafeMutableRawPointer
        private let outSize = ZSTD_DStreamOutSize()
        private var fed = false
        /// 0 = el marco acabó justo en el último byte; >0 = faltan datos.
        private var hint = 0

        init() throws {
            guard let d = ZSTD_createDCtx() else { throw ZstdError("sin memoria para descomprimir") }
            ctx = d
            out = UnsafeMutableRawPointer.allocate(byteCount: outSize, alignment: 16)
            let r = ZSTD_DCtx_setParameter(d, ZSTD_d_windowLogMax, Zstd.windowLog)
            if ZSTD_isError(r) != 0 { ZSTD_freeDCtx(d); out.deallocate(); throw ZstdError(code: r) }
        }

        deinit {
            ZSTD_freeDCtx(ctx)
            out.deallocate()
        }

        func write(_ data: Data, sink: (Data) throws -> Void) throws {
            if data.isEmpty { return }
            fed = true
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
                while input.pos < input.size {
                    var output = ZSTD_outBuffer(dst: out, size: outSize, pos: 0)
                    hint = ZSTD_decompressStream(ctx, &output, &input)
                    if ZSTD_isError(hint) != 0 { throw ZstdError(code: hint) }
                    if output.pos > 0 { try sink(Data(bytes: out, count: output.pos)) }
                }
            }
        }

        /// Falla si el flujo se cortó antes del final del marco (un archivo truncado).
        func finish() throws {
            guard fed, hint == 0 else { throw ZstdError("el archivo está incompleto") }
        }
    }
}
