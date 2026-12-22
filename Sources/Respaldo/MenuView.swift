import SwiftUI

struct MenuView: View {
    @EnvironmentObject var store: Store
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    var inWindow = false
    @State private var showPassword = false

    var body: some View {
        if !store.settings.setupDone {
            if inWindow {
                WizardView()
            } else {
                VStack(spacing: 10) {
                    Text("Respaldo aún no está configurada").font(.headline)
                    Button("Configurar ahora") {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "main")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .frame(width: 300)
            }
        } else {
            dashboard
        }
    }

    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if !store.destinationReady {
                Label("iCloud Drive no está activado. Las copias esperan hasta que lo actives.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            if !store.hasPassword {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.open.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tus copias no están cifradas").font(.callout.bold())
                        Text("Cualquiera con acceso a iCloud o al disco podría leerlas.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Poner contraseña") { showPassword = true }
                            .controlSize(.small)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            }

            if store.settings.routes.isEmpty {
                EmptyState()
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(store.settings.routes) { RouteRow(route: $0) }
                }
            }

            Divider()
            footer
        }
        .padding(inWindow ? 20 : 14)
        .frame(width: inWindow ? 440 : 360)
        .sheet(isPresented: $showPassword) { PasswordSheet().environmentObject(store) }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let next = nextText { Text(next).font(.caption).foregroundStyle(.secondary) }
            HStack {
                if store.running.isEmpty {
                    Button("Copiar ahora") { store.backupAllNow() }
                        .disabled(store.settings.routes.isEmpty)
                } else {
                    Button("Detener") { store.cancelAll() }
                }
                Button("Restaurar…") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "restore")
                }
                .disabled(store.settings.routes.isEmpty)
                Button { NSWorkspace.shared.open(store.destination) } label: { Image(systemName: "folder") }
                    .help("Abrir la carpeta de copias")
                    .disabled(!store.destinationReady)
                Spacer()
                Button("Ajustes") {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
                if !inWindow { Button("Salir") { NSApp.terminate(nil) } }
            }
        }
    }

    private var nextText: String? {
        if let why = store.pauseReason { return "Copias programadas en pausa: \(why)." }
        guard store.running.isEmpty, let next = store.nextRun else { return nil }
        return "Próxima copia: " + next.formatted(.dateTime.weekday(.wide).hour().minute())
    }

    // MARK: Cabecera

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: statusSymbol).foregroundStyle(statusColor).font(.title3)
            VStack(alignment: .leading, spacing: 0) {
                Text(statusTitle).font(.headline)
                if let sub = statusDetail { Text(sub).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private var active: [BackupRoute] { store.settings.routes.filter(\.enabled) }
    private var failed: Int { active.filter { $0.lastOutcome == .failed }.count }
    private var warned: Int { active.filter { $0.lastOutcome == .warning }.count }
    private var review: Int { active.filter { $0.pendingReview != nil }.count }

    private var statusSymbol: String {
        if !store.running.isEmpty { return "arrow.triangle.2.circlepath" }
        if failed > 0 { return "xmark.octagon.fill" }
        if review > 0 || warned > 0 || !store.destinationReady { return "exclamationmark.triangle.fill" }
        return "checkmark.shield.fill"
    }

    private var statusColor: Color {
        if !store.running.isEmpty { return .accentColor }
        if failed > 0 { return .red }
        if review > 0 || warned > 0 || !store.destinationReady { return .orange }
        return .green
    }

    private var statusTitle: String {
        if !store.running.isEmpty { return "Copiando…" }
        if store.settings.routes.isEmpty { return "Sin carpetas" }
        if review > 0 { return "Revisa unos cambios" }
        if failed > 0 { return failed == 1 ? "1 copia ha fallado" : "\(failed) copias han fallado" }
        if warned > 0 { return "Copias con avisos" }
        if store.settings.routes.allSatisfy({ $0.lastRun == nil }) { return "Pendiente de la primera copia" }
        return "Todo protegido"
    }

    private var statusDetail: String? {
        guard let last = store.settings.routes.compactMap(\.lastRun).max() else { return nil }
        return "Última copia " + last.formatted(.relative(presentation: .named))
    }
}

private struct EmptyState: View {
    @EnvironmentObject var store: Store
    private let home = FileManager.default.homeDirectoryForCurrentUser

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Elige qué quieres proteger").font(.subheadline)
            HStack {
                ForEach([("Escritorio", "Desktop"), ("Descargas", "Downloads"), ("Documentos", "Documents")], id: \.1) { label, folder in
                    Button(label) { store.addRoute(url: home.appendingPathComponent(folder)) }
                }
                Button("Otra…") { pick() }
            }
        }
    }

    private func pick() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Añadir"
        if p.runModal() == .OK { p.urls.forEach(store.addRoute) }
    }
}

private enum Fmt {
    static func bytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    static func duration(_ s: TimeInterval) -> String {
        if s < 1 { return "<1 s" }
        let f = DateComponentsFormatter()
        f.allowedUnits = s >= 3600 ? [.hour, .minute] : (s >= 60 ? [.minute, .second] : [.second])
        f.unitsStyle = .abbreviated
        return f.string(from: s) ?? ""
    }
}

private struct RouteRow: View {
    @EnvironmentObject var store: Store
    let route: BackupRoute

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                icon.frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(route.name).lineLimit(1)
                        if route.encrypt { Image(systemName: "lock.fill").foregroundStyle(.secondary).font(.caption2) }
                    }
                    Text(subtitle).font(.caption).foregroundStyle(subtitleColor).lineLimit(2)
                }
                Spacer()
                action
            }
            if let p = store.progress[route.id] { ProgressDetail(p: p) }
            if route.lastOutcome == .warning, route.pendingReview == nil, !store.running.contains(route.id),
               let msg = route.lastMessage {
                Text(msg).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Ver lista de omitidos") {
                    let dir = Paths.supportDir.appendingPathComponent("omitidos")
                    NSWorkspace.shared.open(dir)
                }
                .controlSize(.small)
            }
            if let why = route.pendingReview {
                Text(why).font(.caption).foregroundStyle(.orange)
                HStack {
                    Button("Copiar igualmente") { store.confirmReview(route.id) }
                    Button("Abrir carpeta") { NSWorkspace.shared.open(URL(fileURLWithPath: route.sourcePath)) }
                }
                .controlSize(.small)
            }
        }
        .opacity(route.enabled ? 1 : 0.5)
    }

    @ViewBuilder private var action: some View {
        if store.running.contains(route.id) {
            Button { store.cancel(route.id) } label: { Image(systemName: "stop.fill") }
                .buttonStyle(.borderless)
                .help("Detener esta copia")
        } else {
            Button { store.backupNow(route.id) } label: { Image(systemName: "play.fill") }
                .buttonStyle(.borderless)
                .help("Copiar ahora")
                .disabled(!route.enabled || route.pendingReview != nil)
        }
    }

    @ViewBuilder private var icon: some View {
        if store.running.contains(route.id) {
            ProgressView().controlSize(.small)
        } else if route.pendingReview != nil {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else {
            switch route.lastOutcome {
            case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .cancelled: Image(systemName: "stop.circle.fill").foregroundStyle(.secondary)
            case nil: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
            }
        }
    }

    private var subtitleColor: Color {
        route.lastOutcome == .failed ? .red : .secondary
    }

    private var subtitle: String {
        if let p = store.progress[route.id] {
            return [p.kind?.label, p.phase.rawValue + "…"].compactMap { $0 }.joined(separator: " · ")
        }
        if route.pendingReview != nil { return "Parada: cambios masivos" }
        guard let last = route.lastRun else { return route.enabled ? "Pendiente" : "Desactivada" }
        if route.lastOutcome == .failed || route.lastOutcome == .cancelled { return route.lastMessage ?? "Error" }
        var parts: [String] = []
        if let k = route.lastKind { parts.append(k.label) }
        if let f = route.lastFiles, route.lastKind != .unchanged { parts.append("\(f.formatted()) archivos") }
        if let s = route.lastSizeBytes, s > 0 { parts.append(Fmt.bytes(s)) }
        if let d = route.lastDuration { parts.append(Fmt.duration(d)) }
        parts.append(last.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }
}

private struct ProgressDetail: View {
    let p: RunProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let f = p.fraction {
                ProgressView(value: f)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Text(detail).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private var detail: String {
        switch p.phase {
        case .scanning:
            return "\(p.filesDone.formatted()) archivos · \(Fmt.bytes(p.bytesDone)) encontrados"
        case .compressing:
            var s = "\(p.filesDone.formatted()) de \(p.filesTotal.formatted()) archivos · \(Fmt.bytes(p.bytesDone)) de \(Fmt.bytes(p.bytesTotal))"
            if let r = p.remaining { s += " · quedan ~" + Fmt.duration(r) }
            return s
        case .mirroring:
            return "\(p.filesDone) de \(p.filesTotal) archivos copiados a la réplica"
        default:
            return "\(p.filesTotal.formatted()) archivos · \(Fmt.bytes(p.bytesTotal))"
        }
    }
}
