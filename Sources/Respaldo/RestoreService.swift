import Foundation

struct RestorePoint: Identifiable, Hashable {
    let id: String           // sello de la copia, p. ej. "2026-10-25_1900"
    let date: Date
    let kind: BackupKind
    let manifestURL: URL
    let encrypted: Bool
}

/// Reconstruye el contenido de cualquier punto: la copia completa + los incrementales hasta ese momento.
/// Restaura siempre en una carpeta nueva y sin sobrescribir nada. Entiende las copias `.tar.zst` y los `.zip` de las primeras versiones.
enum RestoreService {
    enum RestoreError: LocalizedError {
        case missingManifest(String), missingArchive(String), needsSecret, unzipFailed(String), unknownFormat(String)
        var errorDescription: String? {
            switch self {
            case .missingManifest(let id): "Falta la ficha de la copia \(id) en el destino; no se puede reconstruir la cadena."
            case .missingArchive(let n): "Falta el archivo «\(n)» en el destino."
            case .needsSecret: "Esta copia está cifrada: hace falta la contraseña o la clave de recuperación."
            case .unzipFailed(let m): "No se pudo extraer: \(m)"
            case .unknownFormat(let n): "«\(n)» no es un formato de copia que esta versión conozca."
            }
        }
    }

    private static let idFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return f
    }()

    // MARK: Puntos disponibles

    /// Copias de una ruta, de la más reciente a la más antigua. Solo mira nombres de archivo (es instantáneo).
    static func points(in routeDir: URL, name: String) -> [RestorePoint] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: routeDir.path)) ?? []
        let esc = NSRegularExpression.escapedPattern(for: name)
        let pattern = "^\(esc)_(\\d{4}-\\d{2}-\\d{2}_\\d{4}(?:-\\d+)?)\\.manifest\\.json(\\.enc)?$"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }

        var out: [RestorePoint] = []
        for file in names {
            let range = NSRange(file.startIndex..., in: file)
            guard let m = re.firstMatch(in: file, range: range), let r = Range(m.range(at: 1), in: file) else { continue }
            let id = String(file[r])
            let stamp = String(id.prefix(15))
            guard let date = idFormatter.date(from: stamp) else { continue }
            let isFull = names.contains { $0.hasPrefix("\(name)_\(id)_full.") }
            out.append(RestorePoint(id: id, date: date, kind: isFull ? .full : .incremental,
                                    manifestURL: routeDir.appendingPathComponent(file),
                                    encrypted: file.hasSuffix(".enc")))
        }
        return out.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    // MARK: Manifiestos y cadena

    static func loadManifest(_ point: RestorePoint, secret: Secret?) throws -> Manifest {
        var url = point.manifestURL
        try CloudDownload.ensureLocal(url)   // macOS también puede haber quitado los manifiestos de local
        var temp: URL?
        defer { if let temp { try? FileManager.default.removeItem(at: temp.deletingLastPathComponent()) } }
        if point.encrypted {
            guard let secret else { throw RestoreError.needsSecret }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-man-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = dir.appendingPathComponent("manifest.json")
            temp = out
            try Crypto.decrypt(input: url, output: out, secret: secret)
            url = out
        }
        return try Manifest.unpack(Data(contentsOf: url))
    }

    struct Chain {
        let dir: URL
        let manifests: [Manifest]     // de la completa al punto pedido
        var target: Manifest { manifests[manifests.count - 1] }
    }

    static func chain(for point: RestorePoint, all points: [RestorePoint], dir: URL, secret: Secret?) throws -> Chain {
        var list: [Manifest] = []
        var current = try loadManifest(point, secret: secret)
        list.append(current)
        while current.kind != .full {
            guard let baseID = current.baseID, let base = points.first(where: { $0.id == baseID }) else {
                throw RestoreError.missingManifest(current.baseID ?? "?")
            }
            current = try loadManifest(base, secret: secret)
            list.append(current)
        }
        return Chain(dir: dir, manifests: list.reversed())
    }

    // MARK: Restaurar

    struct Outcome {
        var restored = 0
        var missing: [String] = []
        /// Se restauraron, pero su contenido no coincide con la huella SHA-256 anotada al copiarlos.
        var corrupt: [String] = []
        /// Archivos que existían en este punto pero no se pudieron guardar al copiar (ilegibles o cambiando); figuran en el manifiesto.
        var omitted: [String] = []
        /// Primer mensaje de error de las herramientas, si hubo alguno (para explicar por qué faltan archivos).
        var detail: String?
        var folder: URL
    }

    /// Restaura `paths` (o todo si es nil) en una carpeta nueva dentro de `parent`.
    static func restore(chain: Chain, paths: [String]?, into parent: URL, secret: Secret?,
                        progress: (Int, Int) -> Void = { _, _ in }) throws -> Outcome {
        let fm = FileManager.default
        let target = chain.target
        let wanted = (paths ?? Array(target.index.keys)).filter { target.index[$0] != nil }.sorted()   // orden estable: si hay choque de nombres, gana siempre el mismo
        // Un manifiesto sin cifrar es JSON editable: nunca se escribe fuera de la carpeta de restauración.
        guard isSafeComponent(target.topFolder) else { throw RestoreError.unzipFailed("el manifiesto tiene una carpeta raíz no válida") }

        // Qué copia de la cadena tiene la versión más reciente de cada archivo.
        var owner: [String: Manifest] = [:]
        for m in chain.manifests { for f in m.files { owner[f] = m } }

        var byArchive: [String: (Manifest, [String])] = [:]
        var missing: [String] = []
        // En un volumen que no distingue mayúsculas ni formas Unicode, dos nombres distintos del origen serían el mismo archivo:
        // el segundo se pisaría. Se avisa en vez de perderlo en silencio.
        let caseSensitive = (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        var taken = Set<String>()
        for p in wanted {
            guard isSafeRelative(p), isSafeComponent(owner[p]?.topFolder ?? ""), let m = owner[p], let a = m.archive else { missing.append(p); continue }
            if !caseSensitive, !taken.insert((m.topFolder + "/" + p).precomposedStringWithCanonicalMapping.lowercased()).inserted {
                missing.append(p); continue
            }
            byArchive[a, default: (m, [])].1.append(p)
        }

        try CloudDownload.checkSpace(for: byArchive.keys.map { chain.dir.appendingPathComponent($0) })

        let folder = uniqueFolder(in: parent, name: "Respaldo restaurado \(target.routeName) \(target.id)".replacingOccurrences(of: "/", with: "-"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let work = fm.temporaryDirectory.appendingPathComponent("respaldo-restore-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        var done = 0
        var corrupt: [String] = []
        var detail: String?
        let total = wanted.count - missing.count
        for (archiveName, entry) in byArchive.sorted(by: { $0.key < $1.key }) {
            let (m, rels) = entry
            let src = chain.dir.appendingPathComponent(archiveName)
            guard fm.fileExists(atPath: src.path) else { throw RestoreError.missingArchive(archiveName) }
            let encrypted = archiveName.hasSuffix(".enc")
            if encrypted && secret == nil { throw RestoreError.needsSecret }
            try CloudDownload.ensureLocal(src)

            if archiveName.hasSuffix(".tar.zst") || archiveName.hasSuffix(".tar.zst.enc") {
                let base = done
                let r = try extractTar(src, secret: encrypted ? secret : nil, manifest: m, rels: rels, folder: folder) { n in
                    progress(base + n, total)
                }
                corrupt += r.corrupt
                if detail == nil { detail = r.note }
                done += rels.count
            } else if archiveName.hasSuffix(".zip") || archiveName.hasSuffix(".zip.enc") {
                var zip = src
                if encrypted, let secret {
                    zip = work.appendingPathComponent(String(archiveName.dropLast(4)))
                    try Crypto.decrypt(input: src, output: zip, secret: secret)
                }
                for batch in rels.chunked(100) {
                    // unzip borra tabuladores y saltos de línea de los nombres: esos se extraen con bsdtar, que los respeta.
                    let (odd, plain) = (batch.filter(hasControlCharacter), batch.filter { !hasControlCharacter($0) })
                    if !plain.isEmpty {
                        try runUnzip(["-n", "-q", zip.path, "-d", folder.path] + plain.map { escapeForUnzip(m.topFolder + "/" + $0) })
                    }
                    if !odd.isEmpty {
                        try runTool("/usr/bin/bsdtar", ["-x", "-k", "-f", zip.path, "-C", folder.path]
                                    + odd.map { escapeForUnzip(m.topFolder + "/" + $0) })
                    }
                    progress(done + batch.count, total)
                    done += batch.count
                }
                if zip != src { try? fm.removeItem(at: zip) }   // temporal descifrado propio
            } else {
                throw RestoreError.unknownFormat(archiveName)
            }
        }
        // No nos fiamos del código de salida de las herramientas: se comprueba qué ha aparecido de verdad.
        done = 0
        for rel in wanted where !missing.contains(rel) {
            let m = owner[rel]!
            if (try? fm.attributesOfItem(atPath: folder.appendingPathComponent(m.topFolder + "/" + rel).path)) != nil {
                done += 1
            } else {
                missing.append(rel)
            }
        }
        progress(done, total)
        // Enlaces simbólicos: se recrean tal cual estaban (también los rotos). Nunca se sobrescribe nada.
        for (rel, dest) in (target.links ?? [:]).sorted(by: { $0.key < $1.key }) where paths == nil || paths!.contains(rel) {
            guard isSafeRelative(rel), !hasSymlinkAncestor(folder, target.topFolder + "/" + rel) else { missing.append(rel); continue }
            let link = folder.appendingPathComponent(target.topFolder + "/" + rel)
            guard (try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil, !fm.fileExists(atPath: link.path) else { continue }
            try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.createSymbolicLink(atPath: link.path, withDestinationPath: dest)) == nil { missing.append(rel) } else { done += 1 }
        }
        let wantedSet = paths.map(Set.init)
        let omitted = (target.omitted ?? []).filter { wantedSet?.contains($0) ?? true }
        return Outcome(restored: done, missing: missing, corrupt: corrupt, omitted: omitted, detail: detail, folder: folder)
    }

    // MARK: Extraer de un .tar.zst

    /// Extrae solo `rels` de un `.tar.zst`: la copia se descifra y descomprime por tubería, un filtro deja pasar únicamente esos
    /// archivos y `bsdtar` los escribe sin sobrescribir nada. Devuelve los que no coinciden con su huella SHA-256.
    /// Si solo se piden unos pocos, se deja de leer en cuanto aparecen todos.
    private static func extractTar(_ src: URL, secret: Secret?, manifest m: Manifest, rels: [String], folder: URL,
                                   progress: (Int) -> Void) throws -> (corrupt: [String], note: String?) {
        signal(SIGPIPE, SIG_IGN)
        let prefix = m.topFolder + "/"
        let wanted = Set(rels.map { prefix + $0 })
        return try withoutActuallyEscaping(progress) { progress in
            let extractor = try Bsdtar(folder: folder)
            var seen = Set<String>()
            var corrupt: [String] = []
            let reader = TarReader(wantHashes: m.hashes != nil, include: { wanted.contains($0) }, emit: { try extractor.write($0) }) { e in
                guard wanted.contains(e.name), seen.insert(e.name).inserted else { return }
                let rel = String(e.name.dropFirst(prefix.count))
                if let want = m.hashes?[rel], let got = e.sha256, want != got { corrupt.append(rel) }
                if seen.count % 100 == 0 || seen.count == wanted.count { progress(seen.count) }
            }
            do {
                try ArchiveIO.decodeTar(file: src, secret: secret, into: reader, stopWhen: { seen.count >= wanted.count })
            } catch {
                let detail = extractor.abort()
                if error is Crypto.CryptoError { throw error }
                if CloudDownload.isTimeout(error) { throw CloudDownload.DownloadError.timedOut(src.lastPathComponent) }
                throw RestoreError.unzipFailed(detail ?? "la copia está dañada o incompleta (\(error.localizedDescription))")
            }
            // Si bsdtar no pudo crear algún archivo (nombre no válido en ese disco, permisos…) no se aborta: lo que falte
            // figura como «no restaurado» tras comprobar qué ha aparecido de verdad, y el motivo se enseña.
            return (corrupt, extractor.finish())
        }
    }

    private final class Bsdtar {
        private let process = Process()
        private let input = Pipe()
        private let errFile: URL

        init(folder: URL) throws {
            errFile = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-bsdtar-\(UUID().uuidString).err")
            FileManager.default.createFile(atPath: errFile.path, contents: nil)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
            process.arguments = ["-x", "-k", "-f", "-", "-C", folder.path]
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = try FileHandle(forWritingTo: errFile)
            try process.run()
        }

        deinit { try? FileManager.default.removeItem(at: errFile) }

        func write(_ d: Data) throws { try input.fileHandleForWriting.write(contentsOf: d) }

        /// La primera queja de bsdtar es la causa real; la última siempre es «Error exit delayed from previous errors».
        private var lastError: String? {
            (try? String(contentsOf: errFile, encoding: .utf8))?.split(separator: "\n").first.map(String.init)
        }

        /// Espera a que acabe y devuelve el motivo si salió con error.
        func finish() -> String? {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? nil : (lastError ?? "bsdtar terminó con código \(process.terminationStatus)")
        }

        /// Cierra la tubería y devuelve lo que bsdtar dijo, que suele ser la causa real del fallo.
        @discardableResult
        func abort() -> String? {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            return lastError
        }
    }

    // MARK: Prueba de restauración

    struct CheckReport {
        var point: RestorePoint
        var checked: Int
        var message: String
    }

    /// Reconstruye una muestra de la copia más reciente y comprueba que sale bien. No toca nada del usuario.
    static func sampleCheck(routeDir: URL, name: String, secret: Secret?, samples: Int = 5) throws -> CheckReport? {
        let pts = points(in: routeDir, name: name)
        guard let latest = pts.first else { return nil }
        let chain = try chain(for: latest, all: pts, dir: routeDir, secret: secret)

        // Toda la cadena debe estar en el destino.
        for m in chain.manifests {
            if let a = m.archive, !FileManager.default.fileExists(atPath: routeDir.appendingPathComponent(a).path) {
                throw RestoreError.missingArchive(a)
            }
        }
        // Muestra: archivos de la copia más reciente que tenga contenido (así solo se abre un archivo).
        guard let newest = chain.manifests.last(where: { !$0.files.isEmpty }) else {
            return CheckReport(point: latest, checked: 0, message: "Cadena completa; sin archivos nuevos que probar")
        }
        // Solo archivos que siguen vigentes en el último punto: uno borrado después no se restaura y no es una avería.
        let current = chain.target.index
        let sample = Array(newest.files.filter { current[$0] != nil }.shuffled().prefix(samples))
        guard !sample.isEmpty else { return CheckReport(point: latest, checked: 0, message: "Cadena completa; sin archivos vigentes que probar") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Reconstruimos solo con esa copia: restore() usa el dueño de cada archivo, que es esa.
        let out = try restore(chain: chain, paths: sample, into: tmp, secret: secret)
        var bad: [String] = []
        for rel in sample {
            let f = out.folder.appendingPathComponent(newest.topFolder + "/" + rel)
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            // Con huellas SHA-256 ya basta (restore() las compara); el tamaño del escaneo puede diferir si el archivo creció.
            if newest.hashes == nil, let expected = newest.index[rel]?.size, size != expected, (try? f.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true {
                bad.append(rel)
            }
        }
        guard bad.isEmpty, out.missing.isEmpty, out.corrupt.isEmpty else {
            throw RestoreError.unzipFailed("\(bad.count + out.missing.count + out.corrupt.count) de \(sample.count) archivos de prueba no coinciden")
        }
        return CheckReport(point: latest, checked: sample.count,
                           message: "\(sample.count) archivos de prueba restaurados y comprobados")
    }

    // MARK: Utilidades

    /// Una sola parte de ruta: no vacía, sin «/» y que no suba de nivel.
    static func isSafeComponent(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && !s.contains("/") && !s.contains("\0")
    }

    /// Ruta relativa de un manifiesto: sin empezar por «/» ni partes «..».
    static func isSafeRelative(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("/") && !s.contains("\0") && !s.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." }
    }

    /// true si alguna parte ya existente de `rel` (dentro de `root`) es un enlace simbólico: crear algo ahí saldría de la carpeta.
    static func hasSymlinkAncestor(_ root: URL, _ rel: String) -> Bool {
        var url = root
        for part in rel.split(separator: "/").dropLast() {
            url.appendPathComponent(String(part))
            var st = stat()
            if lstat(url.path, &st) != 0 { return false }
            if (st.st_mode & S_IFMT) == S_IFLNK { return true }
        }
        return false
    }

    /// unzip interpreta *, ?, [ ] y \ como comodines: se escapan para que el nombre sea literal.
    static func escapeForUnzip(_ s: String) -> String {
        var out = ""
        for c in s {
            if "*?[]\\".contains(c) { out.append("\\") }
            out.append(c)
        }
        return out
    }

    private static func uniqueFolder(in parent: URL, name: String) -> URL {
        let fm = FileManager.default
        var url = parent.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = parent.appendingPathComponent("\(name) (\(n))")
            n += 1
        }
        return url
    }

    private static func hasControlCharacter(_ s: String) -> Bool {
        s.contains { $0 == "\n" || $0 == "\r" || $0 == "\t" }
    }

    private static func runTool(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw RestoreError.unzipFailed(String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? "código \(p.terminationStatus)")
        }
    }

    private static func runUnzip(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        // 0 = bien; 11 = "ningún archivo coincide" (p. ej. ya existía y -n lo saltó).
        guard p.terminationStatus == 0 || p.terminationStatus == 11 else {
            throw RestoreError.unzipFailed(String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? "código \(p.terminationStatus)")
        }
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
