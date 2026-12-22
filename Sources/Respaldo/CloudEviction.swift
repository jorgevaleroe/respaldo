import Foundation

/// Copias en iCloud Drive: iCloud Drive vive en el disco del Mac, así que cada copia ocupa sitio en local hasta que macOS decide
/// quitar el contenido de los archivos ya subidos, y eso puede tardar días. Aquí, en cuanto iCloud confirma que una copia está
/// subida, se le pide que quite la copia local («evict»): el archivo sigue en iCloud y se descarga solo si hace falta restaurar.
///
/// No borra nada: solo quita el contenido local de archivos que iCloud ya tiene guardados. Solo toca archivos de copia
/// (`.tar.zst` y `.tar.zst.enc`); los manifiestos son pequeños y se leen al abrir Restaurar, así que se quedan en local.
enum CloudEviction {
    struct Status: Equatable {
        var ubiquitous: Bool
        var uploaded: Bool
        var uploading: Bool
        var hasLocalCopy: Bool
        var conflicts: Bool
    }

    struct Report: Equatable {
        var evicted = 0
        var bytes: Int64 = 0
    }

    static func isArchive(_ name: String) -> Bool {
        !name.hasPrefix(".") && (name.hasSuffix(".tar.zst") || name.hasSuffix(".tar.zst.enc"))
    }

    static func status(_ url: URL) -> Status? {
        var u = url
        u.removeAllCachedResourceValues()   // el estado de subida cambia por debajo: no fiarse de la caché de URL
        guard let v = try? u.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey,
            .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey,
        ]) else { return nil }
        return Status(ubiquitous: v.isUbiquitousItem ?? false,
                      uploaded: v.ubiquitousItemIsUploaded ?? false,
                      uploading: v.ubiquitousItemIsUploading ?? false,
                      hasLocalCopy: v.ubiquitousItemDownloadingStatus.map { $0 != .notDownloaded } ?? false,
                      conflicts: v.ubiquitousItemHasUnresolvedConflicts ?? false)
    }

    /// Solo con todo a favor: en iCloud, subido del todo, sin subida en marcha, sin conflictos y con contenido en local.
    static func canEvict(_ s: Status) -> Bool {
        s.ubiquitous && s.uploaded && !s.uploading && !s.conflicts && s.hasLocalCopy
    }

    /// Quita la copia local de las copias ya subidas de una carpeta de ruta. `status` y `evict` se sustituyen en las pruebas.
    static func evictUploaded(in dir: URL,
                              status: (URL) -> Status? = CloudEviction.status,
                              evict: (URL) throws -> Void = { try FileManager.default.evictUbiquitousItem(at: $0) }) -> Report {
        let fm = FileManager.default
        var report = Report()
        for name in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where isArchive(name) {
            let url = dir.appendingPathComponent(name)
            guard let s = status(url), canEvict(s) else { continue }
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            do {
                try evict(url)
                report.evicted += 1
                report.bytes += size
            } catch {
                continue   // ocupado o iCloud no quiere ahora: se vuelve a intentar en la siguiente pasada
            }
        }
        return report
    }
}
