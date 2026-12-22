import Foundation
import CryptoKit

struct BackupResult {
    var outcome: RunOutcome
    var message: String
    var sizeBytes: Int64?
    var kind: BackupKind?
    var files: Int?
    var duration: Double?
    /// Si no es nil la copia NO se hizo: hay cambios sospechosos y se espera a que el usuario confirme.
    var review: String?
}

/// Regla de oro: el motor solo LEE las rutas de origen y solo AÑADE archivos al destino.
/// Lo único que elimina son sus propios temporales (carpeta `respaldo-*` en el directorio temporal
/// y el `.partial` que él mismo acaba de crear si la copia falla). Nunca borra copias antiguas.
///
/// Una ruta se copia como cadena: una copia COMPLETA y, después, copias INCREMENTALES que solo
/// contienen lo que cambió. Cada copia lleva su manifiesto (`.manifest.json`) con el estado exacto.
enum BackupEngine {
    struct Options {
        var incremental = true
        var fullEveryDays = 28
        var maxIncrementals = 30
        /// Si el incremental pesa más de esta fracción del total, sale más a cuenta hacer una completa.
        var fullThreshold = 0.6
        /// Saltarse la revisión de cambios masivos (el usuario ya la confirmó).
        var force = false
        /// Equilibrada (nivel 10) o máxima (19, bastante más lenta, unos MB menos).
        var compression = Zstd.Level.balanced
        /// Espacio que una copia deja SIEMPRE libre en el disco del Mac: si no cabe sin bajar de aquí, no empieza, y si a
        /// mitad de camino se baja de aquí (porque otra cosa está llenando el disco), se detiene y borra lo que llevaba.
        var systemReserve: Int64 = 15 << 30
        /// Lo mismo en un destino que no es el disco del Mac (externo, NAS).
        var otherReserve: Int64 = 1 << 30
        /// Cada cuántos bytes leídos del origen se vuelve a mirar el espacio libre mientras se comprime.
        var spaceCheckEvery: Int64 = 128 << 20
        /// Espacio libre real de un volumen; las pruebas lo sustituyen para simular un disco lleno.
        var freeSpace: @Sendable (URL) -> Int64? = { BackupEngine.realFreeBytes($0) }
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return f
    }()

    private static let suspiciousExtensions: Set<String> = [
        "locked", "lockbit", "encrypted", "crypt", "crypted", "enc", "wncry", "ryk", "conti", "cerber", "zepto",
    ]

    static func run(route: BackupRoute, source: URL, destinationRoot: URL, password: String?, recoveryKey: String? = nil,
                    stateDir: URL, options: Options = Options(), control: RunControl = RunControl(),
                    progress: @escaping @Sendable (RunProgress) -> Void = { _ in }) async -> BackupResult {
        await Task.detached(priority: .background) {
            runSync(route: route, source: source, destinationRoot: destinationRoot, password: password,
                    recoveryKey: recoveryKey, stateDir: stateDir, options: options, control: control, progress: progress)
        }.value
    }

    // MARK: - Ejecución

    private static func runSync(route: BackupRoute, source: URL, destinationRoot: URL, password: String?,
                                recoveryKey: String?, stateDir: URL, options: Options, control: RunControl,
                                progress: @escaping @Sendable (RunProgress) -> Void) -> BackupResult {
        let started = Date()
        let fm = FileManager.default

        func done(_ o: RunOutcome, _ m: String, kind: BackupKind? = nil, size: Int64? = nil,
                  files: Int? = nil, review: String? = nil) -> BackupResult {
            BackupResult(outcome: o, message: m, sizeBytes: size, kind: kind, files: files,
                         duration: Date().timeIntervalSince(started), review: review)
        }
        var lowSpaceMessage: String?
        func cancelled() -> BackupResult {
            switch control.reason {
            case .lowBattery: done(.cancelled, "Detenida: batería baja")
            case .quitting: done(.cancelled, "Detenida al cerrar la app")
            // Cuenta como fallo, no como parada: así se reintenta en una hora y no en bucle, y se avisa al usuario.
            case .lowDiskSpace: done(.failed, lowSpaceMessage ?? "Copia detenida para no llenar el disco")
            default: done(.cancelled, "Detenida por ti")
            }
        }
        var prog = RunProgress(phase: .scanning, startedAt: started)
        func report() { progress(prog) }

        guard fm.fileExists(atPath: source.path) else { return done(.failed, "La carpeta de origen no existe") }
        if route.encrypt && (password ?? "").isEmpty {
            return done(.failed, "Falta la contraseña de cifrado (Ajustes → General)")
        }

        let safeName = route.name.replacingOccurrences(of: "/", with: "-")
        let routeDir = destinationRoot.appendingPathComponent(safeName)
        do { try fm.createDirectory(at: routeDir, withIntermediateDirectories: true) } catch {
            return done(.failed, "No se puede crear el destino: \(error.localizedDescription)")
        }
        removeStalePartials(routeDir, safeName)

        // 1. Analizar: qué hay, cuánto pesa, qué cambió.
        report()
        guard let scan = Scanner.scan(source: source, patterns: route.exclusionPatterns, control: control,
                                      progress: { n, b in
                                          prog.filesDone = n; prog.bytesDone = b; report()
                                      }) else { return cancelled() }

        let stateURL = stateDir.appendingPathComponent("\(route.id.uuidString).json")
        var state = RouteState.load(stateURL)
        let savedRatio = state?.fullRatio   // sirve aunque la cadena esté rota: los datos son los mismos
        if let s = state, !chainIntact(s, routeDir, safeName) { state = nil }   // cadena rota → completa

        var kind = BackupKind.full
        if let s = state, options.incremental,
           Date().timeIntervalSince(s.fullDate) < Double(options.fullEveryDays) * 86_400,
           s.incCount < options.maxIncrementals,
           sameProtection(s.lastID, routeDir, safeName, password: route.encrypt ? password : nil,
                          recoveryKey: recoveryKey) {
            kind = .incremental
        }

        var members: [String] = scan.index.keys.sorted()
        var deleted: [String] = []
        if kind == .incremental, let s = state {
            let changed = scan.index.filter { s.index[$0.key] != $0.value }.keys.sorted()
            deleted = s.index.keys.filter { scan.index[$0] == nil }.sorted()
            let changedBytes = changed.reduce(Int64(0)) { $0 + (scan.index[$1]?.size ?? 0) }

            if changed.isEmpty && deleted.isEmpty && (s.links ?? [:]) == scan.links {
                return done(.ok, "Sin cambios desde la última copia", kind: .unchanged, size: 0, files: 0)
            }
            // Cambios masivos: puede ser ransomware, un git checkout enorme o un borrado accidental.
            if !options.force && s.index.count >= 50 {
                let n = Double(s.index.count)
                let badExt = changed.filter { suspiciousExtensions.contains(($0 as NSString).pathExtension.lowercased()) }.count
                if Double(changed.count) / n > 0.5 || Double(deleted.count) / n > 0.4
                    || (changed.count >= 20 && Double(badExt) / Double(changed.count) > 0.3) {
                    let why = "\(changed.count) archivos modificados y \(deleted.count) desaparecidos de \(s.index.count). Revísalo antes de copiar."
                    return done(.warning, "Cambios masivos detectados", review: why)
                }
            }
            if Double(changedBytes) > Double(scan.bytes) * options.fullThreshold, scan.bytes > 0 {
                kind = .full
            } else {
                members = changed
            }
        }
        // Comprobar de antemano qué no se puede leer: así la lista de omitidos no depende de lo que cuente zip.
        let sourceRoot = source.resolvingSymlinksInPath()
        let preUnreadable = Set(members.filter { access(sourceRoot.appendingPathComponent($0).path, R_OK) != 0 })
        members.removeAll { preUnreadable.contains($0) }
        let archiveBytes = members.reduce(Int64(0)) { $0 + (scan.index[$1]?.size ?? 0) }
        prog.kind = kind
        prog.filesTotal = members.count
        prog.bytesTotal = archiveBytes
        prog.filesDone = 0
        prog.bytesDone = 0

        // 2. Comprobar espacio antes de empezar, no a mitad de camino.
        let work = fm.temporaryDirectory.appendingPathComponent("respaldo-\(UUID().uuidString)")
        do { try fm.createDirectory(at: work, withIntermediateDirectories: true) } catch {
            return done(.failed, "Sin espacio temporal: \(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: work) }

        // Si el destino está en el mismo disco que el temporal (iCloud Drive vive en el disco del Mac), la copia se prepara en
        // el temporal y al final se MUEVE: es un cambio de nombre, no copia nada. Si está en otro disco (externo, NAS), se
        // escribe directamente allí con nombre provisional oculto, y el disco del Mac no tiene que alojar la copia entera.
        let sameDisk = sameVolume(work, routeDir)
        let writeDir = sameDisk ? work : routeDir
        let overhead: Int64 = 256 << 20   // manifiesto y margen
        let need = estimatedArchiveSize(bytes: archiveBytes, ratio: savedRatio,
                                        lastFullSize: kind == .full ? lastFullArchiveSize(routeDir, safeName) : nil) + overhead
        func reserve(_ dir: URL) -> Int64 { onSystemDisk(dir) ? options.systemReserve : options.otherReserve }
        func diskName(_ dir: URL) -> String { onSystemDisk(dir) ? "el disco del Mac" : "el destino" }
        func spaceProblem(_ dir: URL, need: Int64) -> String? {
            guard let free = options.freeSpace(dir) else { return nil }
            let keep = reserve(dir)
            guard free - need < keep else { return nil }
            return "Falta espacio en \(diskName(dir)): la copia necesita unos \(fmt(need)), hay \(fmt(free)) libres y siempre se dejan \(fmt(keep)) sin usar"
        }
        if let why = spaceProblem(writeDir, need: need) { return done(.failed, why) }
        if !sameDisk, let why = spaceProblem(work, need: overhead) { return done(.failed, why) }

        // 3. Nombre de la copia (único, sin pisar nada).
        let id = uniqueID(routeDir, safeName)
        let tag = kind == .full ? "full" : "inc"
        let base = "\(safeName)_\(id)_\(tag).tar.zst"
        let fileName = route.encrypt ? base + ".enc" : base
        let top = source.lastPathComponent

        var archive: URL?
        var failedPaths: Set<String> = preUnreadable
        var hashes: [String: String] = [:]
        // Archivo provisional propio en el destino: si la copia no llega a buen término, se borra (nunca otra cosa).
        var partialInDest: URL?
        defer { if let p = partialInDest { try? fm.removeItem(at: p) } }

        if !members.isEmpty {
            // 4. Empaquetar (tar) y comprimir (zstd) en un solo paso, cifrando al vuelo si toca: el contenido en claro nunca toca el disco.
            prog.phase = .compressing; report()
            let file = sameDisk ? work.appendingPathComponent(fileName)
                                : routeDir.appendingPathComponent("." + fileName + ".partial")
            if !sameDisk { partialInDest = file }
            var lastReport = Date.distantPast
            var checkedAt: Int64 = 0
            let packed: Packed
            do {
                packed = try pack(members: members, top: top, sourceRoot: sourceRoot, output: file,
                                  password: route.encrypt ? password : nil, recoveryKey: recoveryKey,
                                  level: options.compression, control: control) { files, bytes in
                    // Vigilar el disco mientras se escribe: si otra cosa lo está llenando, parar antes de dejarlo sin sitio.
                    if bytes - checkedAt >= options.spaceCheckEvery {
                        checkedAt = bytes
                        let keep = reserve(writeDir)
                        if let free = options.freeSpace(writeDir), free < keep {
                            lowSpaceMessage = "Copia detenida para no llenar \(diskName(writeDir)): quedaban \(fmt(free)) libres "
                                + "y siempre se dejan \(fmt(keep)). No se ha guardado nada a medias; se reintentará en una hora"
                            control.cancel(.lowDiskSpace)
                        }
                    }
                    guard Date().timeIntervalSince(lastReport) > 0.25 else { return }
                    lastReport = Date()
                    prog.filesDone = files; prog.bytesDone = bytes; report()
                }
            } catch {
                if control.isCancelled || error is CancellationError { return cancelled() }
                return done(.failed, "No se pudo comprimir: \(error.localizedDescription)")
            }
            if control.isCancelled { return cancelled() }
            failedPaths.formUnion(packed.unreadable)
            failedPaths.formUnion(packed.unreliable)
            hashes = packed.hashes

            // 5. Verificar: se vuelve a leer TODO el archivo (descifrando si hace falta), se descomprime, se comprueba la suma
            //    de control de zstd y el SHA-256 de cada archivo contra el que se calculó al leerlo del origen.
            if !packed.hashes.isEmpty || !packed.unreliable.isEmpty {
                prog.phase = .verifying; report()
                do {
                    try verify(file, password: route.encrypt ? password : nil, recoveryKey: recoveryKey, packed: packed, top: top, control: control)
                } catch {
                    if control.isCancelled || error is CancellationError { return cancelled() }
                    return done(.failed, "La copia no pasó la verificación (\(error.localizedDescription)); no se ha guardado")
                }
                archive = file
            }
            if control.isCancelled { return cancelled() }
        }

        // 7. Manifiesto: qué contiene exactamente esta copia.
        let archived = members.filter { !failedPaths.contains($0) }
        var index = scan.index
        failedPaths.forEach { index.removeValue(forKey: $0) }
        var manifest = Manifest(id: id, date: Date(), routeName: route.name, topFolder: top, kind: kind,
                                baseID: kind == .full ? nil : state?.lastID,
                                fullID: kind == .full ? id : (state?.fullID ?? id),
                                archive: archive?.lastPathComponent, encrypted: route.encrypt,
                                files: archived, deleted: deleted, index: index,
                                unreadable: scan.unreadable + failedPaths.count, links: scan.links,
                                hashes: hashes, omitted: failedPaths.isEmpty ? nil : failedPaths.sorted(), format: "tar.zst")
        manifest.version = 2
        let manifestName = "\(safeName)_\(id).manifest.json"
        var manifestFile = work.appendingPathComponent(manifestName)
        do {
            try manifest.packed().write(to: manifestFile)
            if route.encrypt, let password {
                let enc = work.appendingPathComponent(manifestName + ".enc")
                try encryptVerified(input: manifestFile, output: enc, password: password, recoveryKey: recoveryKey)
                manifestFile = enc
            }
        } catch { return done(.failed, "No se pudo crear el manifiesto: \(error.localizedDescription)") }

        // 8. Al destino: primero el archivo, el manifiesto el último (su presencia da la copia por válida).
        prog.phase = .copying; report()
        var archiveSize: Int64 = 0
        var placedArchive: URL?
        do {
            if let archive {
                archiveSize = Int64((try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let final = routeDir.appendingPathComponent(fileName)
                if archive == partialInDest {
                    // Ya está en el destino y lo verificado es justo ese archivo: solo queda quitarle el nombre provisional.
                    guard !fm.fileExists(atPath: final.path) else { throw CocoaError(.fileWriteFileExists) }
                    try fm.moveItem(at: archive, to: final)
                    partialInDest = nil
                } else {
                    try place(archive, in: routeDir, move: true)
                }
                placedArchive = final
            }
            try place(manifestFile, in: routeDir, move: true)
        } catch {
            if let placedArchive, !manifestExists(routeDir, safeName, id) { try? fm.removeItem(at: placedArchive) }
            return done(.failed, "No se pudo copiar al destino: \(error.localizedDescription)")
        }

        // 9. Recordar el estado para que la próxima copia sepa qué cambió. Lo que no se pudo leer no se anota:
        //    así la siguiente vez se vuelve a intentar con esos archivos.
        var new = RouteState(lastID: id, fullID: manifest.fullID,
                             fullDate: kind == .full ? Date() : (state?.fullDate ?? Date()),
                             incCount: kind == .full ? 0 : (state?.incCount ?? 0) + 1, index: index, links: scan.links,
                             chainFiles: (kind == .full ? [] : (state?.chainFiles ?? []))
                                 + [manifestFile.lastPathComponent] + (placedArchive.map { [$0.lastPathComponent] } ?? []))
        // Cuánto comprimió de verdad la última completa: con eso se calcula el espacio de la siguiente.
        new.fullRatio = (kind == .full && archiveBytes > 0 && archiveSize > 0) ? Double(archiveSize) / Double(archiveBytes) : savedRatio
        try? new.save(to: stateURL)

        let unread = scan.unreadable + failedPaths.count
        if unread > 0 {
            // Nunca se omite nada en silencio: la lista completa queda en un archivo y los primeros nombres, en el aviso.
            let sorted = failedPaths.sorted()
            var detail = ""
            if !sorted.isEmpty {
                let dir = Paths.supportDir.appendingPathComponent("omitidos")
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let report = dir.appendingPathComponent("\(safeName)_\(id).txt")
                try? (sorted.joined(separator: "\n") + "\n").write(to: report, atomically: true, encoding: .utf8)
                detail = ": " + sorted.prefix(3).joined(separator: ", ") + (sorted.count > 3 ? "… Lista completa en \(report.path)" : "")
            }
            return done(.warning, "Copia verificada, pero \(unread) archivos NO están en la copia (ilegibles, enlaces rotos o cambiaron mientras se copiaban)\(detail)",
                        kind: kind, size: archiveSize, files: archived.count)
        }
        let msg = route.encrypt ? "Copia cifrada y verificada" : "Copia verificada"
        return done(.ok, msg, kind: kind, size: archiveSize, files: archived.count)
    }

    // MARK: - Piezas

    private static func fmt(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Espacio libre de verdad. No vale `volumeAvailableCapacityForImportantUsage`: cuenta como libre lo «purgable»
    /// (instantáneas locales de Time Machine, archivos de iCloud), que macOS libera cuando él quiere, no cuando hace falta.
    /// Con ese dato Respaldo creyó tener 48 GB libres cuando había 24, y llenó el disco del Mac (24 nov 2026).
    static func realFreeBytes(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map { Int64($0) }
    }

    static func onSystemDisk(_ url: URL) -> Bool {
        sameVolume(url, URL(fileURLWithPath: NSHomeDirectory()))
    }

    /// Cuánto ocupará la copia ya comprimida. Con la proporción real de la última completa y un 25 % de margen; sin ese dato,
    /// lo que ocupa la última completa del destino más un 30 %; y si no hay nada, el tamaño sin comprimir (nunca más que eso).
    /// Quedarse corto no es peligroso: mientras se comprime se vigila el espacio y la copia se para a tiempo.
    static func estimatedArchiveSize(bytes: Int64, ratio: Double?, lastFullSize: Int64?) -> Int64 {
        let raw = Int64(Double(bytes) * 1.05)
        if let ratio, ratio > 0 { return min(raw, Int64(Double(bytes) * min(1, max(0.05, ratio)) * 1.25)) }
        if let lastFullSize, lastFullSize > 0 { return min(raw, Int64(Double(lastFullSize) * 1.3)) }
        return raw
    }

    /// Tamaño de la completa más reciente que hay en el destino (los nombres llevan la fecha, así que la última en orden es la
    /// más nueva). En iCloud Drive el archivo puede no estar descargado: el tamaño se lee igual y no provoca la descarga.
    private static func lastFullArchiveSize(_ dir: URL, _ name: String) -> Int64? {
        let fm = FileManager.default
        let fulls = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix(name + "_") && $0.contains("_full.tar.zst") && !$0.hasSuffix(".partial") }
        guard let newest = fulls.sorted().last,
              let size = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(newest).path)[.size] as? NSNumber
        else { return nil }
        return size.int64Value
    }

    /// Restos `.partial` de copias propias que murieron a medias en el destino (corte de luz, cierre forzado). Solo los de esta
    /// ruta y con más de un día sin tocarse: uno que se está escribiendo o verificando nunca tiene esa antigüedad.
    private static func removeStalePartials(_ dir: URL, _ name: String) {
        let fm = FileManager.default
        let dayAgo = Date().addingTimeInterval(-86_400)
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("." + name + "_") && f.hasSuffix(".partial") {
            let url = dir.appendingPathComponent(f)
            if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m < dayAgo {
                try? fm.removeItem(at: url)
            }
        }
    }

    private static func manifestExists(_ dir: URL, _ name: String, _ id: String) -> Bool {
        let fm = FileManager.default
        let m = dir.appendingPathComponent("\(name)_\(id).manifest.json")
        return fm.fileExists(atPath: m.path) || fm.fileExists(atPath: m.path + ".enc")
    }

    /// Una cadena se abre entera con un solo secreto: si se activa o quita el cifrado, o cambia la contraseña,
    /// no se puede encadenar sobre la copia anterior y hay que hacer una completa.
    private static func sameProtection(_ id: String, _ dir: URL, _ name: String, password: String?, recoveryKey: String?) -> Bool {
        let plain = dir.appendingPathComponent("\(name)_\(id).manifest.json")
        let encrypted = URL(fileURLWithPath: plain.path + ".enc")
        guard let password else { return FileManager.default.fileExists(atPath: plain.path) }
        guard (try? Crypto.canUnlock(input: encrypted, secret: .password(password))) == true else { return false }
        // Si hay clave de recuperación, también tiene que abrir lo anterior; si no, completa nueva.
        guard let recoveryKey else { return true }
        return (try? Crypto.canUnlock(input: encrypted, secret: .recoveryKey(recoveryKey))) == true
    }

    /// Todos los archivos de la cadena siguen en el destino (si el estado es de una versión anterior, solo se mira el último manifiesto).
    private static func chainIntact(_ s: RouteState, _ dir: URL, _ name: String) -> Bool {
        guard let files = s.chainFiles else { return manifestExists(dir, name, s.lastID) }
        return manifestExists(dir, name, s.lastID) && files.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// Un archivo huérfano (una copia anterior que cayó entre el archivo y el manifiesto) también ocupa el nombre.
    private static func idInUse(_ dir: URL, _ name: String, _ id: String) -> Bool {
        if manifestExists(dir, name, id) { return true }
        let prefix = "\(name)_\(id)_"
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasPrefix(prefix) || $0.hasPrefix("." + prefix) }
    }

    private static func uniqueID(_ dir: URL, _ name: String) -> String {
        let root = stamp.string(from: Date())
        var id = root
        var n = 2
        while idInUse(dir, name, id) {
            id = "\(root)-\(n)"
            n += 1
        }
        return id
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let x = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
              let y = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier else { return false }
        return x.isEqual(y)
    }

    /// Deja `file` en `dir` sin sobrescribir nunca.
    /// - `move: true` (archivos temporales propios): en el mismo disco es un cambio de nombre atómico, sin copiar.
    /// - En otro disco, o con `move: false` (réplicas: el original no se toca), copia con nombre provisional y
    ///   renombra solo si el tamaño coincide.
    static func place(_ file: URL, in dir: URL, move: Bool = false) throws {
        let fm = FileManager.default
        let final = dir.appendingPathComponent(file.lastPathComponent)
        guard !fm.fileExists(atPath: final.path) else { throw CocoaError(.fileWriteFileExists) }
        if move && sameVolume(file, dir) {
            try fm.moveItem(at: file, to: final)
            return
        }
        let partial = dir.appendingPathComponent("." + file.lastPathComponent + ".partial")
        let expected = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        do {
            try fm.copyItem(at: file, to: partial)
            if let h = try? FileHandle(forWritingTo: partial) { try? h.synchronize(); try? h.close() }   // que esté en el disco, no solo en la caché
            let copied = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -2
            guard copied == expected else { throw CocoaError(.fileWriteUnknown) }
            try fm.moveItem(at: partial, to: final)
        } catch {
            try? fm.removeItem(at: partial)   // archivo propio recién creado, nunca uno del usuario
            throw error
        }
    }

    private static func encryptVerified(input: URL, output: URL, password: String, recoveryKey: String?) throws {
        let digest = try Crypto.sha256(of: input)
        try Crypto.encrypt(input: input, output: output, password: password, recoveryKey: recoveryKey)
        // Se comprueba con la contraseña y, si existe, también con la clave de recuperación.
        guard try Crypto.verify(encrypted: output, password: password, matches: digest),
              try recoveryKey.map({ try Crypto.verify(encrypted: output, secret: .recoveryKey($0), matches: digest) }) ?? true
        else {
            throw Crypto.CryptoError.io("la verificación del cifrado falló")
        }
    }

    // MARK: - Empaquetar y verificar

    private struct Packed {
        /// Ruta relativa → SHA-256 del archivo tal como se leyó del origen.
        var hashes: [String: String] = [:]
        var unreadable: Set<String> = []
        /// Cambiaron mientras se leían: están en el tar pero no son fiables, así que no figuran en el manifiesto.
        var unreliable: Set<String> = []
        /// SHA-256 de los bytes que se escribieron (comprimidos), para comprobar que el cifrado no alteró nada.
        var digest: SHA256.Digest = SHA256().finalize()
    }

    /// Destino del flujo comprimido: un archivo normal o uno cifrado al vuelo.
    private final class Sink {
        private let file: FileHandle?
        private let enc: Crypto.StreamEncryptor?

        init(output: URL, password: String?, recoveryKey: String?) throws {
            if let password {
                enc = try Crypto.StreamEncryptor(output: output, password: password, recoveryKey: recoveryKey)
                file = nil
            } else {
                guard FileManager.default.createFile(atPath: output.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                file = try FileHandle(forWritingTo: output)
                enc = nil
            }
        }

        func write(_ d: Data) throws {
            if let enc { try enc.write(d) } else { try file?.write(contentsOf: d) }
        }

        func finish() throws {
            if let enc { try enc.finish() } else { try file?.synchronize(); try file?.close() }
        }

        func abort() {
            enc?.abort()
            try? file?.close()
        }
    }

    private static func pack(members: [String], top: String, sourceRoot: URL, output: URL, password: String?, recoveryKey: String?,
                             level: Zstd.Level, control: RunControl, onProgress: (Int, Int64) -> Void) throws -> Packed {
        let sink = try Sink(output: output, password: password, recoveryKey: recoveryKey)
        var finished = false
        defer { if !finished { sink.abort() } }

        let comp = try Zstd.Compressor(level: Int32(level.rawValue))
        var hasher = SHA256()
        let tar = TarWriter { chunk in
            try comp.write(chunk) { z in
                hasher.update(data: z)
                try sink.write(z)
            }
        }

        var packed = Packed()
        var bytes: Int64 = 0
        for (i, rel) in members.enumerated() {
            if control.isCancelled { throw CancellationError() }
            let added = try tar.add(path: sourceRoot.path + "/" + rel, name: top + "/" + rel, control: control) { n in
                bytes += n
                onProgress(i, bytes)
            }
            switch added {
            case .added(let sha): packed.hashes[rel] = sha
            case .unreadable: packed.unreadable.insert(rel)
            case .unreliable: packed.unreliable.insert(rel)
            }
        }
        try tar.finish()
        try comp.finish { z in
            hasher.update(data: z)
            try sink.write(z)
        }
        try sink.finish()
        finished = true
        packed.digest = hasher.finalize()
        return packed
    }

    private struct VerifyError: LocalizedError {
        let errorDescription: String?
        init(_ m: String) { errorDescription = m }
    }

    /// Relee la copia ya escrita y comprueba, de punta a punta, que contiene exactamente lo que se leyó del origen.
    private static func verify(_ file: URL, password: String?, recoveryKey: String?, packed: Packed, top: String,
                               control: RunControl) throws {
        var expected: [String: String] = [:]
        for (rel, sha) in packed.hashes { expected[top + "/" + rel] = sha }
        let tolerated = Set(packed.unreliable.map { top + "/" + $0 })
        var seen = 0
        var wrong: [String] = [], extra: [String] = []
        let reader = TarReader(wantHashes: true, onEntry: { e in
            guard e.sha256 != nil else { return }
            if let want = expected[e.name] {
                seen += 1
                if e.sha256 != want { wrong.append(e.name) }
            } else if !tolerated.contains(e.name) {
                extra.append(e.name)
            }
        })
        var hasher = SHA256()
        try ArchiveIO.decodeTar(file: file, secret: password.map { .password($0) }, into: reader,
                                observe: { hasher.update(data: $0) }, cancelled: { control.isCancelled })
        if control.isCancelled { return }
        guard hasher.finalize() == packed.digest else { throw VerifyError("el contenido guardado no coincide con el original") }
        if let first = wrong.first { throw VerifyError("\(wrong.count) archivos difieren del origen (por ejemplo «\(first)»)") }
        if seen != expected.count { throw VerifyError("la copia tiene \(seen) archivos y debería tener \(expected.count)") }
        if let first = extra.first { throw VerifyError("la copia contiene archivos inesperados («\(first)»)") }
        // Con cifrado, la clave de recuperación también tiene que abrir la copia.
        if password != nil, let recoveryKey, try !Crypto.canUnlock(input: file, secret: .recoveryKey(recoveryKey)) {
            throw VerifyError("la clave de recuperación no abre la copia")
        }
    }
}
