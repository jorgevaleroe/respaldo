import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    var body: some View {
        TabView {
            RoutesTab().tabItem { Label("Rutas", systemImage: "folder") }
            HistoryTab().tabItem { Label("Historial", systemImage: "clock") }
            GeneralTab().tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 640, height: 480)
        .padding(12)
    }
}

// MARK: - Rutas

private struct RoutesTab: View {
    @EnvironmentObject var store: Store
    @State private var selection: UUID?

    private let home = FileManager.default.homeDirectoryForCurrentUser
    private var quickAdds: [(String, String)] {
        [("Escritorio", "Desktop"), ("Descargas", "Downloads"), ("Documentos", "Documents")]
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading) {
                List(selection: $selection) {
                    ForEach(store.settings.routes) { route in
                        Label(route.name, systemImage: route.encrypt ? "lock.folder" : "folder").tag(route.id)
                    }
                }
                .frame(width: 190)

                HStack {
                    Button { pickFolder() } label: { Image(systemName: "plus") }
                    Button {
                        if let s = selection { store.removeRoutes(ids: [s]); selection = nil }
                    } label: { Image(systemName: "minus") }
                    .disabled(selection == nil)
                    Menu("Rápido") {
                        ForEach(quickAdds, id: \.1) { label, folder in
                            Button(label) { store.addRoute(url: home.appendingPathComponent(folder)) }
                        }
                    }
                }
            }

            if let id = selection, let route = store.binding(for: id) {
                RouteEditor(route: route)
            } else {
                Text("Selecciona o añade una ruta")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func pickFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Añadir"
        if p.runModal() == .OK { p.urls.forEach(store.addRoute) }
    }
}

private struct RouteEditor: View {
    @EnvironmentObject var store: Store
    @State var route: BackupRoute
    @State private var customText = ""

    init(route: BackupRoute) {
        _route = State(initialValue: route)
        _customText = State(initialValue: route.customExclusions.joined(separator: "\n"))
    }

    var body: some View {
        Form {
            Section {
                TextField("Nombre", text: $route.name)
                if store.settings.sharesFolderWithEarlierRoute(route.id) {
                    Text("Otra carpeta ya usa este nombre: cámbialo o esta no se copiará.")
                        .font(.caption).foregroundStyle(.orange)
                }
                LabeledContent("Origen") {
                    Text(route.sourcePath).font(.caption).textSelection(.enabled).lineLimit(2)
                }
                Toggle("Activa", isOn: $route.enabled)
                Toggle("Cifrar con contraseña", isOn: $route.encrypt)
                if route.encrypt && !store.hasPassword {
                    Text("Define la contraseña en la pestaña General o el backup fallará.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section("Comprobación") {
                HStack {
                    Button(store.checking.contains(route.id) ? "Comprobando…" : "Comprobar la última copia ahora") {
                        store.checkNow(route.id)
                    }
                    .disabled(store.checking.contains(route.id) || route.lastRun == nil)
                    if store.checking.contains(route.id) { ProgressView().controlSize(.small) }
                }
                if let m = store.binding(for: route.id)?.lastCheckMessage, let d = store.binding(for: route.id)?.lastCheck {
                    Text("\(d.formatted(date: .abbreviated, time: .shortened)): \(m)").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Reconstruye unos archivos de la última copia y comprueba que salen bien. Se hace sola cada semana.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Excluir") {
                ForEach(ExclusionPreset.all) { preset in
                    Toggle(isOn: Binding(
                        get: { route.presetIDs.contains(preset.id) },
                        set: { on in
                            if on { route.presetIDs.insert(preset.id) } else { route.presetIDs.remove(preset.id) }
                        })) {
                        VStack(alignment: .leading) {
                            Text(preset.name)
                            Text(preset.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Patrones propios (uno por línea, p. ej. */*.mov)").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $customText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 54)
            }
        }
        .formStyle(.grouped)
        .onChange(of: route) { _, new in store.update(merged(new)) }
        .onChange(of: customText) { _, _ in store.update(merged(route)) }
    }

    /// Conserva los datos de estado (última ejecución) que el store pudo haber cambiado.
    private func merged(_ edited: BackupRoute) -> BackupRoute {
        var r = edited
        r.customExclusions = customText.split(separator: "\n").map(String.init)
        if let live = store.binding(for: r.id) {
            r.lastRun = live.lastRun
            r.lastOutcome = live.lastOutcome
            r.lastMessage = live.lastMessage
            r.lastSizeBytes = live.lastSizeBytes
            r.lastKind = live.lastKind
            r.lastFiles = live.lastFiles
            r.lastDuration = live.lastDuration
            r.pendingReview = live.pendingReview
            r.lastCheck = live.lastCheck
            r.lastCheckMessage = live.lastCheckMessage
        }
        return r
    }
}

// MARK: - General

private struct GeneralTab: View {
    @EnvironmentObject var store: Store
    @State private var showPassword = false
    @State private var decryptMessage: String?
    @State private var decryptTarget: URL?
    @State private var decryptPassword = ""
    @State private var decryptWithRecovery = false

    var body: some View {
        Form {
            Section("Destino") {
                LabeledContent("Carpeta") {
                    Text(store.destination.path).font(.caption).textSelection(.enabled).lineLimit(2)
                }
                if store.settings.customDestinationPath == nil && !Paths.iCloudAvailable {
                    Text("iCloud Drive no está activado en este Mac.").font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Button("Cambiar…") { chooseDestination() }
                    if store.settings.customDestinationPath != nil {
                        Button("Usar iCloud Drive") { store.settings.customDestinationPath = nil }
                    }
                }
            }

            Section("Réplica (disco externo, NAS…)") {
                ForEach(store.secondaryStatus, id: \.path) { item in
                    HStack {
                        Image(systemName: "circle.fill").font(.caption2)
                            .foregroundStyle(item.available ? Color.green : Color.orange)
                        Text(item.path).font(.caption).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(item.available ? "conectado" : "no conectado").font(.caption).foregroundStyle(.secondary)
                        Button { store.settings.secondaryPaths.removeAll { $0 == item.path } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                Button("Añadir réplica…") { addSecondary() }
                Text("Cada copia se duplica también ahí: así no dependes de un solo sitio. Si el disco no está conectado, se pone al día cuando lo conectes. Solo se añaden archivos; nunca se borra ni se sobrescribe.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Programación") {
                Picker("Frecuencia", selection: $store.settings.frequency) {
                    ForEach(Frequency.allCases) { Text($0.label).tag($0) }
                }
                if store.settings.frequency == .weekly {
                    Picker("Día", selection: $store.settings.weekday) {
                        ForEach(Array(Calendar.current.weekdaySymbols.enumerated()), id: \.offset) { i, name in
                            Text(name.capitalized).tag(i + 1)
                        }
                    }
                }
                if store.settings.frequency.usesTimeOfDay {
                    DatePicker("Hora", selection: timeBinding, displayedComponents: .hourAndMinute)
                    Text("Si el Mac está apagado o dormido a esa hora, copia en cuanto se pueda.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Copiar solo con el Mac enchufado", isOn: $store.settings.pauseOnBattery)
                Text("Si está desactivado, las copias programadas también se hacen con batería. Con menos del 20 % una copia en curso se detiene sola y sigue al enchufar.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Esperar a una red normal", isOn: $store.settings.pauseOnMetered)
                Text("No sube copias a iCloud si compartes internet del móvil o la red tiene datos limitados.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Compresión", selection: $store.settings.compression) {
                    ForEach(Zstd.Level.allCases) { Text($0.label).tag($0) }
                }
                Text("Equilibrada ahorra casi tanto espacio y tarda mucho menos. Máxima gana unos MB más a cambio de bastante más tiempo. Solo afecta a las copias nuevas.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Avisar también cuando todo va bien", isOn: $store.settings.notifyOnSuccess)
                Toggle("Abrir al iniciar sesión", isOn: Binding(
                    get: { store.launchAtLogin }, set: { store.setLaunchAtLogin($0) }))
                Text("Respaldo nunca borra ni modifica nada: solo lee tus carpetas y añade copias nuevas. Las copias antiguas las gestionas tú.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Cifrado") {
                HStack {
                    Label(store.hasPassword ? "Contraseña guardada en el Llavero" : "Sin contraseña: las copias no están cifradas",
                          systemImage: store.hasPassword ? "lock.fill" : "lock.open.fill")
                        .foregroundStyle(store.hasPassword ? Color.primary : Color.orange)
                    Spacer()
                    Button(store.hasPassword ? "Cambiar…" : "Poner contraseña…") { showPassword = true }
                    if store.hasPassword { Button("Quitar") { store.removePassword() } }
                }
                if store.hasPassword {
                    Button("Ver clave de recuperación…") { store.revealRecoveryKey() }
                    Text("Pide Touch ID o la contraseña del Mac. Es lo que abre tus copias si olvidas la contraseña.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Si pierdes la contraseña no se pueden recuperar las copias cifradas. Guárdala también en un gestor de contraseñas.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Descifrar un backup…") { chooseDecryptFile() }
                if let m = decryptMessage { Text(m).font(.caption) }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showPassword) { PasswordSheet().environmentObject(store) }
        .sheet(item: Binding(get: { decryptTarget.map(IdentifiedURL.init) }, set: { decryptTarget = $0?.url })) { target in
            VStack(alignment: .leading, spacing: 12) {
                Text("Descifrar \(target.url.lastPathComponent)").font(.headline)
                Picker("", selection: $decryptWithRecovery) {
                    Text("Contraseña").tag(false)
                    Text("Clave de recuperación").tag(true)
                }
                .pickerStyle(.segmented)
                SecureField(decryptWithRecovery ? "XXXX-XXXX-XXXX-…" : "Contraseña", text: $decryptPassword)
                HStack {
                    Spacer()
                    Button("Cancelar") { decryptTarget = nil; decryptPassword = "" }
                    Button("Descifrar") { runDecrypt(target.url) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(decryptPassword.isEmpty)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
    }

    private struct IdentifiedURL: Identifiable { let url: URL; var id: URL { url } }

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: store.settings.timeMinutes / 60,
                                      minute: store.settings.timeMinutes % 60, second: 0, of: Date()) ?? Date()
            },
            set: {
                let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                store.settings.timeMinutes = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            })
    }

    private func addSecondary() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.directoryURL = URL(fileURLWithPath: "/Volumes")
        p.prompt = "Usar como réplica"
        if p.runModal() == .OK, let url = p.url, !store.settings.secondaryPaths.contains(url.path) {
            store.settings.secondaryPaths.append(url.path)
            store.mirrorAll()
        }
    }

    private func chooseDestination() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Usar como destino"
        if p.runModal() == .OK, let url = p.url { store.settings.customDestinationPath = url.path }
    }

    private func chooseDecryptFile() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.directoryURL = store.destination
        p.prompt = "Elegir"
        guard p.runModal() == .OK, let url = p.url else { return }
        decryptMessage = nil
        switch Crypto.kind(of: url) {
        case .encrypted:
            decryptTarget = url
        case .plainArchive:
            decryptMessage = "Ese backup no está cifrado: se abre directamente, sin contraseña."
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .unknown:
            decryptMessage = "Ese archivo no es un backup de Respaldo."
        }
    }

    private func runDecrypt(_ input: URL) {
        let secret: Secret = decryptWithRecovery ? .recoveryKey(decryptPassword) : .password(decryptPassword)
        decryptPassword = ""
        decryptTarget = nil
        // «X.tar.zst.enc» → «X.tar.zst». No pisar nada: si ya existe, se guarda junto al original con «.descifrado».
        var name = input.lastPathComponent
        if name.hasSuffix(".enc") { name.removeLast(4) } else { name += ".descifrado" }
        var out = input.deletingLastPathComponent().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: out.path) {
            let ext = [".tar.zst", ".zip"].first { name.hasSuffix($0) } ?? ""
            out = input.deletingLastPathComponent().appendingPathComponent(String(name.dropLast(ext.count)) + ".descifrado" + ext)
        }
        let target = out
        Task.detached {
            do {
                try CloudDownload.ensureLocal(input)
                try Crypto.decrypt(input: input, output: target, secret: secret)
                await MainActor.run {
                    decryptMessage = "Descifrado en \(target.path)"
                    NSWorkspace.shared.activateFileViewerSelecting([target])
                }
            } catch {
                await MainActor.run { decryptMessage = error.localizedDescription }
            }
        }
    }
}

// MARK: - Historial

private struct HistoryTab: View {
    @EnvironmentObject var store: Store
    @State private var shown = 25

    var body: some View {
        if store.settings.history.isEmpty {
            Text("Todavía no se ha hecho ninguna copia.").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
              ForEach(store.settings.history.prefix(shown)) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: symbol(entry.outcome)).foregroundStyle(color(entry.outcome))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.routeName)
                        Text(detail(entry)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(entry.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                        if let s = entry.sizeBytes {
                            Text(ByteCountFormatter.string(fromByteCount: s, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
              }
                if store.settings.history.count > shown {
                    Button("Mostrar 25 más (\(store.settings.history.count - shown) restantes)") { shown += 25 }
                        .buttonStyle(.link)
                }
            }
        }
    }

    private func detail(_ e: HistoryEntry) -> String {
        var parts: [String] = []
        if let k = e.kind { parts.append(k.label) }
        if let f = e.files, e.kind != .unchanged { parts.append("\(f.formatted()) archivos") }
        if let d = e.duration, d >= 1 {
            let f = DateComponentsFormatter()
            f.allowedUnits = d >= 3600 ? [.hour, .minute] : (d >= 60 ? [.minute, .second] : [.second])
            f.unitsStyle = .abbreviated
            parts.append(f.string(from: d) ?? "")
        }
        parts.append(e.message)
        return parts.joined(separator: " · ")
    }

    private func symbol(_ o: RunOutcome) -> String {
        switch o {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .cancelled: "stop.circle.fill"
        }
    }
    private func color(_ o: RunOutcome) -> Color {
        switch o { case .ok: .green; case .warning: .orange; case .failed: .red; case .cancelled: .secondary }
    }
}
