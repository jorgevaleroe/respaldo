import Foundation
import AppKit
import ServiceManagement
import UserNotifications
import LocalAuthentication
import Network

@MainActor
final class Store: ObservableObject {
    @Published var settings = AppSettings() { didSet { save() } }
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var progress: [UUID: RunProgress] = [:]
    @Published private(set) var hasPassword = Keychain.exists()
    @Published var recoveryKeyToShow: String?
    @Published private(set) var checking: Set<UUID> = []
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    private var controls: [UUID: RunControl] = [:]
    private var queueBusy = false
    private var stopQueue = false
    private var timers: [Timer] = []
    private var termSource: DispatchSourceSignal?
    private var lastPostponeNotice: Date?
    private let pathMonitor = NWPathMonitor()
    private var networkIsMetered = false
    private var mirrorBusy = false
    private var evictBusy = false
    private var lastEviction = Date.distantPast
    /// Lecturas de copias en curso desde Restaurar: mientras haya alguna no se quita nada de iCloud en local.
    private var readers = 0

    init() {
        let firstRun = !FileManager.default.fileExists(atPath: Paths.settingsFile.path)
        load()
        removeOrphanTemp()
        if firstRun { setLaunchAtLogin(true) }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.watchBattery() }
        })
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelAll(.quitting) }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let metered = path.isExpensive || path.isConstrained
            Task { @MainActor in self?.networkIsMetered = metered }
        }
        pathMonitor.start(queue: DispatchQueue(label: "respaldo.network"))
        // Al conectar un disco (la réplica puede estar esperándolo) se pone al día.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.mirrorAll() }
        }
        // Si nos cierran con SIGTERM (cierre de sesión, apagado, pkill) no dejamos un zip huérfano trabajando.
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.cancelAll(.quitting) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
        }
        src.resume()
        termSource = src

        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.tick() }
    }

    /// Restos de ejecuciones que murieron a medias (corte de luz, cierre forzado). Son temporales propios.
    private func removeOrphanTemp() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix("respaldo-") {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    // MARK: Destino

    var destination: URL {
        settings.customDestinationPath.map { URL(fileURLWithPath: $0) } ?? Paths.defaultDestination
    }

    /// iCloud Drive activado, o la carpeta personalizada existe.
    var destinationReady: Bool {
        if let custom = settings.customDestinationPath {
            return FileManager.default.fileExists(atPath: custom)
        }
        return Paths.iCloudAvailable
    }

    // MARK: Rutas

    func addRoute(url: URL) {
        guard !settings.routes.contains(where: { $0.sourcePath == url.path }) else { return }
        var r = BackupRoute(name: settings.uniqueRouteName(url.lastPathComponent), sourcePath: url.path)
        r.encrypt = hasPassword
        settings.routes.append(r)
    }

    func removeRoute(path: String) {
        settings.routes.removeAll { $0.sourcePath == path }
    }

    func removeRoutes(ids: Set<UUID>) {
        settings.routes.removeAll { ids.contains($0.id) }
    }

    func binding(for id: UUID) -> BackupRoute? {
        settings.routes.first { $0.id == id }
    }

    func update(_ route: BackupRoute) {
        guard let i = settings.routes.firstIndex(where: { $0.id == route.id }) else { return }
        settings.routes[i] = route
    }

    /// Cierra el asistente: guarda la contraseña (si hay), cifra las rutas elegidas y lanza la primera copia.
    func finishSetup(password: String?) {
        if let password { setPassword(password, encryptRoutes: true) }
        settings.setupDone = true
        if destinationReady { backupAllNow() }
    }

    // MARK: Programación

    /// Última vez que tocaba copiar según el horario (para frecuencias con hora fija).
    private func lastOccurrence(before now: Date) -> Date {
        var c = DateComponents(hour: settings.timeMinutes / 60, minute: settings.timeMinutes % 60)
        if settings.frequency == .weekly { c.weekday = settings.weekday }
        return Calendar.current.nextDate(after: now, matching: c, matchingPolicy: .nextTime, direction: .backward) ?? .distantPast
    }

    private func isDue(_ r: BackupRoute, now: Date) -> Bool {
        guard r.enabled, r.pendingReview == nil, !running.contains(r.id) else { return false }
        guard let last = r.lastRun else { return true }
        if r.lastOutcome == .failed { return now.timeIntervalSince(last) >= 3600 }   // un fallo se reintenta en una hora
        if let iv = settings.frequency.interval { return now.timeIntervalSince(last) >= iv }
        return last < lastOccurrence(before: now)
    }

    /// Próxima copia prevista, para mostrarla.
    var nextRun: Date? {
        let now = Date()
        if let iv = settings.frequency.interval {
            return settings.routes.filter(\.enabled).compactMap { $0.lastRun.map { $0.addingTimeInterval(iv) } }.min()
        }
        var c = DateComponents(hour: settings.timeMinutes / 60, minute: settings.timeMinutes % 60)
        if settings.frequency == .weekly { c.weekday = settings.weekday }
        return Calendar.current.nextDate(after: now, matching: c, matchingPolicy: .nextTime)
    }

    /// Motivo por el que no se lanzan copias programadas ahora mismo (las manuales siempre se pueden).
    var pauseReason: String? {
        if settings.pauseOnBattery && PowerMonitor.onBattery() { return "el Mac funciona con batería" }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return "el Mac está en modo de bajo consumo" }
        // Solo importa si el destino es iCloud: es lo que subiría los GB por esa red.
        if settings.pauseOnMetered && settings.customDestinationPath == nil && networkIsMetered {
            return "la red es de datos limitados"
        }
        return nil
    }

    func tick() {
        evictUploadedCopies()
        guard destinationReady, !queueBusy else { return }
        let due = settings.routes.filter { isDue($0, now: Date()) }.map(\.id)
        guard !due.isEmpty else { scheduleChecks(); return }
        if let why = pauseReason {
            // Se avisa como mucho una vez al día para no molestar.
            if lastPostponeNotice.map({ !Calendar.current.isDateInToday($0) }) ?? true {
                lastPostponeNotice = Date()
                notify(title: "Copia aplazada", body: "Toca copiar, pero \(why). Se hará cuando se pueda.")
            }
            return
        }
        Task { await run(ids: due) }
    }

    // MARK: iCloud: quitar la copia local de lo ya subido

    func beginReading() { readers += 1 }
    func endReading() { readers = max(0, readers - 1) }

    /// Cada 10 minutos, si no se está copiando, replicando, probando ni restaurando nada. Ver `CloudEviction`.
    private func evictUploadedCopies() {
        guard !evictBusy, !queueBusy, !mirrorBusy, checking.isEmpty, readers == 0, destinationReady,
              Date().timeIntervalSince(lastEviction) >= 600 else { return }
        lastEviction = Date()
        let dirs = settings.routes.map { destination.appendingPathComponent($0.name.replacingOccurrences(of: "/", with: "-")) }
        evictBusy = true
        Task {
            _ = await Task.detached(priority: .utility) {
                dirs.reduce(CloudEviction.Report()) { acc, dir in
                    let r = CloudEviction.evictUploaded(in: dir)
                    return CloudEviction.Report(evicted: acc.evicted + r.evicted, bytes: acc.bytes + r.bytes)
                }
            }.value
            evictBusy = false
        }
    }

    // MARK: Ejecución

    func backupAllNow() {
        let ids = settings.routes.filter { $0.enabled && $0.pendingReview == nil }.map(\.id)
        guard confirmOnBattery() else { return }
        Task { await run(ids: ids) }
    }

    func backupNow(_ id: UUID) {
        guard confirmOnBattery() else { return }
        Task { await run(ids: [id]) }
    }

    /// El usuario ha revisado los cambios masivos y quiere copiar igualmente.
    func confirmReview(_ id: UUID) {
        guard var r = binding(for: id) else { return }
        r.pendingReview = nil
        update(r)
        Task { await run(ids: [id], force: true) }
    }

    func cancel(_ id: UUID) {
        controls[id]?.cancel(.user)
    }

    func cancelAll(_ reason: RunControl.Reason = .user) {
        stopQueue = true
        controls.values.forEach { $0.cancel(reason) }
    }

    private func confirmOnBattery() -> Bool {
        guard PowerMonitor.onBattery() else { return true }
        let a = NSAlert()
        a.messageText = "El Mac funciona con batería"
        a.informativeText = "Una copia grande consume bastante. ¿Quieres copiar ahora igualmente?"
        a.addButton(withTitle: "Copiar igualmente")
        a.addButton(withTitle: "Cancelar")
        return a.runModal() == .alertFirstButtonReturn
    }

    private func watchBattery() {
        guard !controls.isEmpty, PowerMonitor.onBattery(), let level = PowerMonitor.batteryLevel(), level < 20 else { return }
        cancelAll(.lowBattery)
        notify(title: "Copia detenida", body: "Batería al \(level) %. Se reanudará cuando conectes el Mac.")
    }

    private func run(ids: [UUID], force: Bool = false) async {
        guard !queueBusy else { return }
        queueBusy = true
        stopQueue = false
        defer { queueBusy = false }
        // El Llavero solo se toca si alguna ruta va cifrada, y fuera del hilo de la interfaz (puede pedir permiso).
        let needsSecrets = ids.contains { binding(for: $0)?.encrypt == true }
        let (password, recovery): (String?, String?) = needsSecrets
            ? await Task.detached {
                // Si se deniega la primera lectura no se pide la segunda: sin contraseña no hay copia cifrada.
                guard let p = Keychain.get() else { return (nil, nil) }
                return (p, Keychain.get(Keychain.recoveryAccount))
            }.value
            : (nil, nil)
        // Guardada pero ilegible (permiso denegado, o la app cambió de firma) no es lo mismo que no tenerla.
        let passwordBlocked = needsSecrets && password == nil && Keychain.exists()

        for id in ids {
            if stopQueue { break }
            guard let route = binding(for: id) else { continue }
            guard destinationReady else {
                finish(id, BackupResult(outcome: .failed, message: "Destino no disponible (¿iCloud Drive desactivado?)"), reason: nil)
                continue
            }
            if settings.sharesFolderWithEarlierRoute(id) {
                finish(id, BackupResult(outcome: .failed, message: "Otra carpeta ya se llama «\(route.name)»: cambia el nombre en Ajustes → Rutas"), reason: nil)
                continue
            }
            if route.encrypt && passwordBlocked {
                finish(id, BackupResult(outcome: .failed, message: "macOS no ha dado acceso a la contraseña guardada. Pulsa Copiar ahora y elige «Permitir siempre»"), reason: nil)
                continue
            }
            // Sin la clave de recuperación la copia solo se abriría con la contraseña: mejor no hacerla y decirlo.
            if route.encrypt && (password ?? "").isEmpty == false && (recovery ?? "").isEmpty {
                finish(id, BackupResult(outcome: .failed, message: "No se pudo leer la clave de recuperación del Llavero. Permite el acceso; si la clave no existe, vuelve a poner la contraseña en Ajustes → General"), reason: nil)
                continue
            }
            let control = RunControl()
            controls[id] = control
            running.insert(id)
            progress[id] = RunProgress(phase: .scanning)

            var options = BackupEngine.Options()
            options.force = force
            options.compression = settings.compression
            let result = await BackupEngine.run(
                route: route, source: URL(fileURLWithPath: route.sourcePath), destinationRoot: destination,
                password: password, recoveryKey: recovery, stateDir: Paths.stateDir, options: options, control: control,
                progress: { [weak self] p in Task { @MainActor in self?.progress[id] = p } })

            running.remove(id)
            progress[id] = nil
            controls[id] = nil
            finish(id, result, reason: control.reason)
            if result.outcome != .failed && result.outcome != .cancelled && result.review == nil { await mirror(route: route) }
        }
    }

    // MARK: Réplica

    var secondaryStatus: [(path: String, available: Bool)] {
        settings.secondaryPaths.map { ($0, FileManager.default.fileExists(atPath: $0)) }
    }

    /// Pone al día todas las réplicas disponibles (p. ej. al conectar el disco externo).
    func mirrorAll() {
        guard !queueBusy, !mirrorBusy, !evictBusy else { return }
        Task { for r in settings.routes where r.lastRun != nil { await mirror(route: r) } }
    }

    private func mirror(route: BackupRoute) async {
        guard !settings.secondaryPaths.isEmpty else { return }
        mirrorBusy = true
        defer { mirrorBusy = false }
        let dir = destination.appendingPathComponent(route.name.replacingOccurrences(of: "/", with: "-"))
        guard FileManager.default.fileExists(atPath: dir.path) else { return }

        for path in settings.secondaryPaths {
            guard FileManager.default.fileExists(atPath: path) else { continue }   // desconectado: se hará cuando vuelva
            let control = RunControl()
            controls[route.id] = control
            let id = route.id
            let r: Mirror.Result = await Task.detached(priority: .background) {
                Mirror.sync(routeDir: dir, to: URL(fileURLWithPath: path), control: control) { done, total in
                    Task { @MainActor in
                        var p = RunProgress(phase: .mirroring)
                        p.filesDone = done; p.filesTotal = total
                        self.progress[id] = p
                    }
                }
            }.value
            controls[route.id] = nil
            progress[route.id] = nil

            let label = URL(fileURLWithPath: path).lastPathComponent
            if let e = r.error {
                notify(title: "⚠️ Réplica incompleta (\(label))", body: "\(route.name): \(e)")
                addHistory(route.name, .warning, "Réplica en «\(label)»: \(e)")
            } else if r.conflicts > 0 {
                addHistory(route.name, .warning, "Réplica en «\(label)»: \(r.conflicts) archivos distintos con el mismo nombre; no se han tocado")
            } else if r.copied > 0 {
                addHistory(route.name, .ok, "Réplica en «\(label)»: \(r.copied) archivos, \(ByteCountFormatter.string(fromByteCount: r.bytes, countStyle: .file))")
            }
        }
    }

    private func addHistory(_ name: String, _ outcome: RunOutcome, _ message: String) {
        settings.history.insert(HistoryEntry(date: Date(), routeName: name, outcome: outcome, message: message), at: 0)
        if settings.history.count > 200 { settings.history.removeLast(settings.history.count - 200) }
    }

    private func finish(_ id: UUID, _ result: BackupResult, reason: RunControl.Reason?) {
        guard var r = binding(for: id) else { return }

        if let why = result.review {
            r.pendingReview = why
            r.lastMessage = result.message
            update(r)
            notify(title: "⚠️ Cambios masivos en \(r.name)", body: "No se ha copiado. \(why)")
            return
        }

        // Una parada por batería o cierre no cuenta como intento: se reintenta en cuanto se pueda.
        let countsAsRun = !(result.outcome == .cancelled && reason != .user)
        if countsAsRun { r.lastRun = Date() }
        r.lastOutcome = result.outcome
        r.lastMessage = result.message
        r.lastSizeBytes = result.sizeBytes
        r.lastKind = result.kind
        r.lastFiles = result.files
        r.lastDuration = result.duration
        update(r)

        settings.history.insert(HistoryEntry(date: Date(), routeName: r.name, outcome: result.outcome,
                                             message: result.message, sizeBytes: result.sizeBytes,
                                             kind: result.kind, files: result.files, duration: result.duration), at: 0)
        if settings.history.count > 200 { settings.history.removeLast(settings.history.count - 200) }

        switch result.outcome {
        case .ok:
            if settings.notifyOnSuccess && result.kind != .unchanged {
                notify(title: "Copia de \(r.name) correcta", body: summary(result))
            }
        case .warning:
            notify(title: "Copia de \(r.name) con avisos", body: result.message)
        case .failed:
            notify(title: "⚠️ Falló la copia de \(r.name)", body: result.message)
        case .cancelled:
            break
        }
    }

    func summary(_ r: BackupResult) -> String {
        var parts: [String] = []
        if let k = r.kind { parts.append(k.label) }
        if let f = r.files { parts.append("\(f.formatted()) archivos") }
        if let s = r.sizeBytes { parts.append(ByteCountFormatter.string(fromByteCount: s, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }

    private func notify(title: String, body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    // MARK: Cifrado

    func setPassword(_ p: String, encryptRoutes: Bool) {
        hasPassword = Keychain.set(p)
        if hasPassword && encryptRoutes {
            for i in settings.routes.indices { settings.routes[i].encrypt = true }
        }
        // La clave de recuperación se crea una vez y se enseña una sola vez; cambiar la contraseña no la cambia.
        if hasPassword && !Keychain.exists(Keychain.recoveryAccount) {
            let key = RecoveryKey.generate()
            if Keychain.set(key, account: Keychain.recoveryAccount) { recoveryKeyToShow = key }
        }
    }

    /// Volver a ver la clave de recuperación exige autenticarse (Touch ID o contraseña del Mac).
    func revealRecoveryKey() {
        guard Keychain.exists(Keychain.recoveryAccount) else { return }
        Task {
            guard await authenticate("Mostrar la clave de recuperación de Respaldo") else { return }
            recoveryKeyToShow = await Task.detached { Keychain.get(Keychain.recoveryAccount) }.value
        }
    }

    /// Lee la contraseña guardada (puede pedir permiso al Llavero) sin bloquear la interfaz.
    func loadSecret() async -> Secret? {
        await Task.detached { Keychain.get().map { Secret.password($0) } }.value
    }

    /// Touch ID o contraseña del Mac. Para acciones del usuario que dan acceso a secretos.
    func authenticate(_ reason: String) async -> Bool {
        await withCheckedContinuation { cont in
            LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
                cont.resume(returning: ok)
            }
        }
    }

    func removePassword() {
        Keychain.delete()
        hasPassword = false
    }

    // MARK: Prueba de restauración

    /// Cada semana, en reposo, se reconstruye una muestra de la última copia de cada ruta.
    private func scheduleChecks() {
        guard queueBusy == false, checking.isEmpty, !evictBusy, destinationReady else { return }
        let weekAgo = Date().addingTimeInterval(-7 * 86_400)
        guard let r = settings.routes.first(where: {
            $0.enabled && $0.lastRun != nil && $0.lastOutcome != .failed && ($0.lastCheck.map { $0 < weekAgo } ?? true)
        }) else { return }
        checkNow(r.id)
    }

    func checkNow(_ id: UUID) {
        guard let route = binding(for: id), !checking.contains(id) else { return }
        checking.insert(id)
        let dir = destination.appendingPathComponent(route.name.replacingOccurrences(of: "/", with: "-"))
        let name = route.name.replacingOccurrences(of: "/", with: "-")
        let encrypted = RestoreService.points(in: dir, name: name).first?.encrypted == true
        Task {
            let result: Result<RestoreService.CheckReport?, Error> = await Task.detached(priority: .utility) {
                let secret = encrypted ? Keychain.get().map { Secret.password($0) } : nil
                return Result { try RestoreService.sampleCheck(routeDir: dir, name: name, secret: secret) }
            }.value
            checking.remove(id)
            guard var r = binding(for: id) else { return }
            r.lastCheck = Date()
            var outcome = RunOutcome.ok
            switch result {
            case .success(let report):
                r.lastCheckMessage = report?.message ?? "Aún no hay copias que probar"
            case .failure(let e):
                outcome = .failed
                r.lastCheckMessage = e.localizedDescription
                notify(title: "⚠️ Prueba de restauración fallida: \(r.name)", body: e.localizedDescription)
            }
            update(r)
            settings.history.insert(HistoryEntry(date: Date(), routeName: r.name, outcome: outcome,
                                                 message: "Prueba de restauración: \(r.lastCheckMessage ?? "")"), at: 0)
        }
    }

    // MARK: Inicio con el sistema

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            notify(title: "Respaldo", body: "No se pudo cambiar el inicio automático: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Persistencia

    private func load() {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: Paths.settingsFile),
              let s = try? dec.decode(AppSettings.self, from: data) else { return }
        settings = s
    }

    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(settings) { try? data.write(to: Paths.settingsFile, options: .atomic) }
    }
}
