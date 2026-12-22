import Foundation
import IOKit.ps

enum RunPhase: String {
    case scanning = "Analizando carpeta"
    case compressing = "Comprimiendo"
    case verifying = "Verificando"
    case encrypting = "Cifrando"
    case copying = "Copiando al destino"
    case mirroring = "Copiando a la réplica"
}

struct RunProgress {
    var phase: RunPhase
    var kind: BackupKind?
    var filesDone = 0
    var filesTotal = 0
    var bytesDone: Int64 = 0
    var bytesTotal: Int64 = 0
    var startedAt = Date()

    /// 0...1 si hay base para calcularlo.
    var fraction: Double? {
        guard phase == .compressing, bytesTotal > 0 else { return nil }
        return min(1, Double(bytesDone) / Double(bytesTotal))
    }

    /// Estimación de lo que queda, solo cuando ya hay datos suficientes para que sea razonable.
    var remaining: TimeInterval? {
        guard let f = fraction, f > 0.03 else { return nil }
        let elapsed = Date().timeIntervalSince(startedAt)
        return elapsed / f - elapsed
    }
}

/// Permite detener una copia en curso desde otro hilo y matar el proceso hijo con ella.
final class RunControl: @unchecked Sendable {
    enum Reason { case user, lowBattery, quitting, lowDiskSpace }

    private let lock = NSLock()
    private var _reason: Reason?
    private var process: Process?

    var isCancelled: Bool { lock.withLock { _reason != nil } }
    var reason: Reason? { lock.withLock { _reason } }

    func cancel(_ reason: Reason) {
        let p: Process? = lock.withLock {
            if _reason == nil { _reason = reason }
            return process
        }
        p?.terminate()
    }

    func attach(_ p: Process) {
        let stop = lock.withLock { () -> Bool in
            process = p
            return _reason != nil
        }
        if stop { p.terminate() }
    }

    func detach() { lock.withLock { process = nil } }
}

struct FileMeta: Codable, Hashable {
    var size: Int64
    var mtime: Double
}
typealias FileIndex = [String: FileMeta]

/// Lo que había en la última copia de una ruta. Vive en local; el destino tiene su propio manifiesto.
struct RouteState: Codable {
    var lastID: String
    var fullID: String
    var fullDate: Date
    var incCount: Int
    var index: FileIndex
    var links: [String: String]? = nil
    /// Nombres de todos los archivos de la cadena (manifiestos y copias, de la completa a la última): si falta uno,
    /// seguir con incrementales sería construir sobre algo que ya no se puede restaurar.
    var chainFiles: [String]? = nil
    /// Tamaño comprimido / tamaño original de la última copia completa, para calcular el espacio de la siguiente.
    var fullRatio: Double? = nil

    static func load(_ url: URL) -> RouteState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(RouteState.self, from: data)
    }

    func save(to url: URL) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try e.encode(self).write(to: url, options: .atomic)
    }
}

/// Ficha de cada copia que se guarda junto al archivo: sirve para restaurar y para saber qué contiene.
extension Manifest {
    /// JSON comprimido con zstd: el índice de 300 000 archivos es texto muy repetitivo y pasa de decenas de MB a unos pocos.
    func packed() throws -> Data {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return try Zstd.compress(e.encode(self))
    }

    /// Lee tanto el formato comprimido como el JSON plano de las copias anteriores.
    static func unpack(_ data: Data) throws -> Manifest {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(Manifest.self, from: Zstd.isFrame(data) ? Zstd.decompress(data) : data)
    }
}

struct Manifest: Codable {
    var version = 1
    var id: String
    var date: Date
    var routeName: String
    var topFolder: String
    var kind: BackupKind
    var baseID: String?
    var fullID: String
    var archive: String?
    var encrypted: Bool
    /// Rutas relativas que contiene el archivo de esta copia.
    var files: [String]
    /// Rutas que existían en la copia anterior y ya no.
    var deleted: [String]
    /// Estado completo de la carpeta en este momento.
    var index: FileIndex
    var unreadable: Int
    /// Enlaces simbólicos (ruta → destino tal cual). No van en el archivo: se anotan aquí y se recrean al restaurar.
    var links: [String: String]? = nil
    /// SHA-256 de cada archivo de esta copia (ruta relativa → hex). Las copias anteriores a la versión 2 no lo tienen.
    var hashes: [String: String]? = nil
    /// Archivos de esta copia que no se pudieron guardar (ilegibles o que cambiaron mientras se leían).
    var omitted: [String]? = nil
    /// "tar.zst"; nil = zip de las primeras versiones.
    var format: String? = nil
}

/// Recorre la carpeta una sola vez: cuenta, mide y descarta lo excluido sin entrar en esas carpetas.
enum Scanner {
    struct Result {
        var index: FileIndex = [:]
        var links: [String: String] = [:]
        var bytes: Int64 = 0
        var unreadable = 0
    }

    static func matches(_ patterns: [String], _ path: String) -> Bool {
        patterns.contains { fnmatch($0, path, 0) == 0 }
    }

    /// Devuelve nil si se canceló. Pide los atributos al sistema en bloque (rápido) y saca la ruta relativa
    /// por niveles de profundidad, así no depende de cómo se normalice /var o /private.
    static func scan(source: URL, patterns: [String], control: RunControl,
                     progress: (Int, Int64) -> Void) -> Result? {
        let top = source.lastPathComponent
        var result = Result()
        var unreadable = 0
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey,
                                      .fileSizeKey, .contentModificationDateKey]
        guard let e = FileManager.default.enumerator(at: source.resolvingSymlinksInPath(), includingPropertiesForKeys: keys,
                                                     options: [], errorHandler: { _, _ in unreadable += 1; return true })
        else {
            result.unreadable = 1
            return result
        }

        var n = 0
        for case let url as URL in e {
            if control.isCancelled { return nil }
            let rel = url.pathComponents.suffix(e.level).joined(separator: "/")
            let full = top + "/" + rel
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { unreadable += 1; continue }

            if v.isDirectory == true && v.isSymbolicLink != true {
                if matches(patterns, full + "/") { e.skipDescendants() }
                continue
            }
            guard v.isRegularFile == true || v.isSymbolicLink == true else { continue }
            if matches(patterns, full) { continue }
            if v.isSymbolicLink == true {
                if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) { result.links[rel] = dest }
                else { unreadable += 1 }
                continue
            }

            let size = Int64(v.fileSize ?? 0)
            result.index[rel] = FileMeta(size: size, mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0)
            result.bytes += size
            n += 1
            if n % 2000 == 0 { progress(n, result.bytes) }
        }
        result.unreadable = unreadable
        progress(n, result.bytes)
        return result
    }
}

enum PowerMonitor {
    /// true si el Mac funciona con batería (no conectado a corriente).
    static func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }

    /// Carga de la batería en %, nil si no hay batería (sobremesa).
    static func batteryLevel() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            return cur * 100 / max
        }
        return nil
    }
}
