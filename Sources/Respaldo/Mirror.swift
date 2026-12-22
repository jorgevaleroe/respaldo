import Foundation

/// Réplica añadir-solo: deja en un segundo destino los mismos archivos que el principal.
/// Copia lo que falta (primero los zips, el manifiesto el último) y nunca sobrescribe ni borra nada.
/// Si el disco estuvo desconectado, la siguiente vez se pone al día solo.
enum Mirror {
    struct Result {
        var copied = 0
        var bytes: Int64 = 0
        var conflicts = 0          // mismo nombre con tamaño distinto: no se toca, se avisa
        var error: String?
    }

    static func sync(routeDir: URL, to secondaryRoot: URL, control: RunControl = RunControl(),
                     progress: (Int, Int) -> Void = { _, _ in }) -> Result {
        let fm = FileManager.default
        var result = Result()
        let target = secondaryRoot.appendingPathComponent(routeDir.lastPathComponent)
        do { try fm.createDirectory(at: target, withIntermediateDirectories: true) } catch {
            result.error = "No se puede escribir en el destino: \(error.localizedDescription)"
            return result
        }

        // Los ocultos (.partial, .DS_Store) no son copias. Los manifiestos van los últimos.
        let all = ((try? fm.contentsOfDirectory(atPath: routeDir.path)) ?? []).filter { !$0.hasPrefix(".") }
        let ordered = all.filter { !$0.contains(".manifest.json") }.sorted() + all.filter { $0.contains(".manifest.json") }.sorted()

        var todo: [(URL, Int64)] = []
        for name in ordered {
            let src = routeDir.appendingPathComponent(name)
            let size = Int64((try? src.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let dst = target.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) {
                let have = Int64((try? dst.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
                if have != size { result.conflicts += 1 }
                continue
            }
            todo.append((src, size))
        }

        let need = todo.reduce(Int64(0)) { $0 + $1.1 }
        if let free = BackupEngine.realFreeBytes(target), free < need + 256 << 20 {
            let f: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            result.error = "Sin espacio en la réplica: faltan \(f(need)) y hay \(f(free)) libres"
            return result
        }

        for (i, item) in todo.enumerated() {
            if control.isCancelled { result.error = "Réplica detenida"; return result }
            progress(i, todo.count)
            do {
                try BackupEngine.place(item.0, in: target)
                result.copied += 1
                result.bytes += item.1
            } catch {
                result.error = "No se pudo copiar \(item.0.lastPathComponent): \(error.localizedDescription)"
                return result
            }
        }
        progress(todo.count, todo.count)
        return result
    }
}
