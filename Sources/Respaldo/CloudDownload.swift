import Foundation

/// Lo contrario de `CloudEviction`: traer de iCloud una copia antes de leerla. Leer directamente un archivo que solo está en
/// iCloud lo descarga, pero macOS corta la lectura a los ~60 s (ETIMEDOUT) si aún no ha llegado, y parecería una copia dañada.
enum CloudDownload {
    enum DownloadError: LocalizedError {
        case timedOut(String), failed(String, String), noSpace(needed: Int64, free: Int64)
        var errorDescription: String? {
            func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
            switch self {
            case .timedOut(let n): return "iCloud no ha terminado de descargar «\(n)». La copia no está dañada: comprueba la conexión y vuelve a intentarlo."
            case .failed(let n, let why): return "iCloud no puede descargar «\(n)» ahora (\(why)). No significa que la copia esté dañada: comprueba la conexión y vuelve a intentarlo."
            case .noSpace(let needed, let free): return "No hay sitio para descargar la copia de iCloud: ocupa \(size(needed)) y quedan \(size(free)) en el disco del Mac."
            }
        }
    }

    /// Lo que se le pregunta al sistema; se sustituye en las pruebas.
    struct System {
        /// true si el archivo no tiene contenido en local (solo mira sus atributos: no lo descarga).
        var isRemote: (URL) -> Bool = { url in
            var st = stat()
            return lstat(url.path, &st) == 0 && st.st_flags & UInt32(SF_DATALESS) != 0
        }
        var start: (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
        var problem: (URL) -> Error? = { url in
            var u = url
            u.removeAllCachedResourceValues()
            return (try? u.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]))?.ubiquitousItemDownloadingError
        }
        /// Incluye lo que macOS puede liberar: aquí solo se rechaza lo que no cabe de ninguna manera.
        var freeSpace: (URL) -> Int64? = { url in
            (try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        }
        var now: () -> Date = Date.init
        var wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Falla antes de empezar si lo que falta por descargar no cabe en el disco.
    static func checkSpace(for urls: [URL], system: System = System()) throws {
        let remote = urls.filter(system.isRemote)
        guard let first = remote.first, let free = system.freeSpace(first) else { return }
        let needed = remote.reduce(Int64(0)) { $0 + size($1) }
        if needed > free { throw DownloadError.noSpace(needed: needed, free: free) }
    }

    /// Vuelve cuando el contenido está en local. Bloquea: llamar siempre fuera del hilo principal.
    static func ensureLocal(_ url: URL, system: System = System()) throws {
        guard system.isRemote(url) else { return }
        try checkSpace(for: [url], system: system)
        let name = url.lastPathComponent
        let begin = system.now()
        // Al menos 10 minutos; en copias grandes, lo que tardaría a 500 KB/s.
        let limit = max(600, Double(size(url)) / 500_000)
        var lastStart = Date.distantPast
        var failingSince: Date?
        while system.isRemote(url) {
            let now = system.now()
            if now.timeIntervalSince(begin) > limit { throw DownloadError.timedOut(name) }
            var problem = system.problem(url)
            if now.timeIntervalSince(lastStart) >= 30 {   // se vuelve a pedir por si iCloud lo ha dejado
                lastStart = now
                do { try system.start(url) } catch { problem = error }
            }
            // Un tropiezo pasajero se perdona; dos minutos seguidos fallando, no.
            if let problem {
                let since = failingSince ?? now
                failingSince = since
                if now.timeIntervalSince(since) >= 120 { throw DownloadError.failed(name, problem.localizedDescription) }
            } else {
                failingSince = nil
            }
            system.wait(1)
        }
    }

    /// ¿Es el corte de lectura de un archivo que iCloud no entregó a tiempo?
    static func isTimeout(_ error: Error) -> Bool {
        var e: NSError? = error as NSError
        while let x = e {
            if x.domain == NSPOSIXErrorDomain, x.code == Int(ETIMEDOUT) { return true }
            e = x.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}
