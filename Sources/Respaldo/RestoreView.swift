import SwiftUI

@MainActor
final class RestoreModel: ObservableObject {
    @Published var routeID: UUID?
    @Published var points: [RestorePoint] = []
    @Published var pointID: String?
    @Published var files: [String] = []
    @Published var index: FileIndex = [:]
    @Published var loading = false
    @Published var error: String?
    @Published var needsSecret = false
    @Published var progress: (done: Int, total: Int)?
    @Published var finished: RestoreService.Outcome?

    private var chain: RestoreService.Chain?
    private(set) var secret: Secret?

    func dir(_ route: BackupRoute, _ store: Store) -> URL {
        store.destination.appendingPathComponent(route.name.replacingOccurrences(of: "/", with: "-"))
    }

    func selectRoute(_ route: BackupRoute?, store: Store) {
        routeID = route?.id
        points = []; pointID = nil; files = []; index = [:]; chain = nil; error = nil; finished = nil
        guard let route else { return }
        points = RestoreService.points(in: dir(route, store), name: route.name.replacingOccurrences(of: "/", with: "-"))
        secret = nil
        if let first = points.first { selectPoint(first.id, route: route, store: store) }
        else { error = "Todavía no hay copias de esta carpeta en el destino." }
    }

    func selectPoint(_ id: String, route: BackupRoute, store: Store) {
        pointID = id
        files = []; index = [:]; chain = nil; error = nil; finished = nil; needsSecret = false
        guard let point = points.first(where: { $0.id == id }) else { return }
        loading = true
        let all = points, directory = dir(route, store)
        Task {
            // Copia cifrada: la contraseña guardada solo se usa tras Touch ID (o la contraseña del Mac).
            if point.encrypted, secret == nil, Keychain.exists() {
                if await store.authenticate("Abrir una copia cifrada de Respaldo") { secret = await store.loadSecret() }
            }
            let secret = self.secret
            store.beginReading()   // mientras se leen copias de iCloud, no se quita su copia local
            let r: Result<RestoreService.Chain, Error> = await Task.detached(priority: .userInitiated) {
                Result { try RestoreService.chain(for: point, all: all, dir: directory, secret: secret) }
            }.value
            store.endReading()
            loading = false
            guard pointID == id else { return }
            switch r {
            case .success(let c):
                chain = c
                index = c.target.index
                files = index.keys.sorted()
            case .failure(let e):
                if point.encrypted {
                    needsSecret = true
                    error = secret == nil ? "Esta copia está cifrada. Escribe la contraseña o la clave de recuperación."
                                          : "La contraseña guardada no abre esta copia. Prueba con otra o con la clave de recuperación."
                } else {
                    error = e.localizedDescription
                }
            }
        }
    }

    func unlock(secret: Secret, route: BackupRoute, store: Store) {
        self.secret = secret
        if let id = pointID { selectPoint(id, route: route, store: store) }
    }

    /// Pide la carpeta de salida y restaura `paths` (todo si es nil) en una carpeta nueva dentro de ella.
    func restore(paths: [String]?, store: Store) {
        guard let chain else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.message = "¿Dónde quieres restaurar? Se creará una carpeta nueva; no se sobrescribe nada."
        panel.prompt = "Restaurar aquí"
        guard panel.runModal() == .OK, let parent = panel.url else { return }

        progress = (0, paths?.count ?? index.count)
        finished = nil; error = nil
        let secret = self.secret
        Task {
            store.beginReading()
            defer { store.endReading() }
            let r: Result<RestoreService.Outcome, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    try RestoreService.restore(chain: chain, paths: paths, into: parent, secret: secret) { done, total in
                        Task { @MainActor in self.progress = (done, total) }
                    }
                }
            }.value
            progress = nil
            switch r {
            case .success(let o):
                finished = o
                NSWorkspace.shared.activateFileViewerSelecting([o.folder])
            case .failure(let e):
                error = e.localizedDescription
            }
        }
    }
}

struct RestoreView: View {
    @EnvironmentObject var store: Store
    @StateObject private var model = RestoreModel()
    @State private var search = ""
    @State private var selection = Set<String>()
    @State private var secretText = ""
    @State private var useRecovery = false

    private var route: BackupRoute? { model.routeID.flatMap(store.binding(for:)) }

    private var matches: [String] {
        search.isEmpty ? model.files : model.files.filter { $0.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Restaurar archivos").font(.title2.bold())
            Text("Elige una carpeta y un momento. Siempre se restaura en una carpeta nueva: no se sobrescribe nada.")
                .foregroundStyle(.secondary)

            HStack {
                Picker("Carpeta", selection: Binding(get: { model.routeID }, set: { id in
                    model.selectRoute(id.flatMap(store.binding(for:)), store: store); selection = []; search = ""
                })) {
                    ForEach(store.settings.routes) { Text($0.name).tag(Optional($0.id)) }
                }
                Picker("Copia", selection: Binding(get: { model.pointID }, set: { id in
                    if let id, let r = route { model.selectPoint(id, route: r, store: store); selection = [] }
                })) {
                    ForEach(model.points) { p in
                        Text("\(p.date.formatted(date: .abbreviated, time: .shortened)) · \(p.kind.label)\(p.encrypted ? " 🔒" : "")")
                            .tag(Optional(p.id))
                    }
                }
            }

            if model.needsSecret { unlockBar }
            if let e = model.error, !model.needsSecret { Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }

            if model.loading {
                ProgressView("Leyendo la copia…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.files.isEmpty {
                content
            } else {
                Spacer()
            }

            footer
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 520)
        .onAppear { if model.routeID == nil { model.selectRoute(store.settings.routes.first, store: store) } }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Buscar por nombre o carpeta…", text: $search)
                .textFieldStyle(.roundedBorder)
            let shown = Array(matches.prefix(400))
            List(shown, id: \.self, selection: $selection) { path in
                HStack {
                    Image(systemName: "doc")
                    Text(path).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let m = model.index[path] {
                        Text(ByteCountFormatter.string(fromByteCount: m.size, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 220)
            Text(matches.count > shown.count
                 ? "Mostrando \(shown.count) de \(matches.count.formatted()) archivos. Afina la búsqueda para ver el resto."
                 : "\(matches.count.formatted()) archivos")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let p = model.progress {
                ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                Text("Restaurando… \(p.done.formatted()) de \(p.total.formatted())").font(.caption).foregroundStyle(.secondary)
            }
            if let f = model.finished {
                Label("Restaurados \(f.restored.formatted()) archivos en «\(f.folder.lastPathComponent)».",
                      systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if !f.missing.isEmpty {
                    Text("\(f.missing.count) archivos no se pudieron restaurar" + (f.detail.map { ": \($0)" } ?? ".")).font(.caption).foregroundStyle(.orange)
                }
                if !f.omitted.isEmpty {
                    Text("\(f.omitted.count) archivos de este punto no se pudieron guardar al hacer la copia (eran ilegibles o estaban cambiando), por ejemplo «\(f.omitted[0])».")
                        .font(.caption).foregroundStyle(.orange)
                }
                if !f.corrupt.isEmpty {
                    Text("\(f.corrupt.count) archivos se restauraron pero no coinciden con la copia original: no te fíes de ellos (por ejemplo «\(f.corrupt[0])»).")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            HStack {
                Button("Restaurar seleccionados (\(selection.count))") { model.restore(paths: Array(selection), store: store) }
                    .disabled(selection.isEmpty || model.progress != nil)
                if !search.isEmpty {
                    Button("Restaurar los \(matches.count.formatted()) resultados") { model.restore(paths: matches, store: store) }
                        .disabled(matches.isEmpty || model.progress != nil)
                }
                Spacer()
                Button("Restaurar todo") { model.restore(paths: nil, store: store) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.files.isEmpty || model.progress != nil)
            }
        }
    }

    private var unlockBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let e = model.error { Text(e).font(.callout).foregroundStyle(.orange) }
            HStack {
                Picker("", selection: $useRecovery) {
                    Text("Contraseña").tag(false)
                    Text("Clave de recuperación").tag(true)
                }
                .pickerStyle(.segmented).frame(width: 260)
                SecureField(useRecovery ? "XXXX-XXXX-…" : "Contraseña", text: $secretText)
                Button("Abrir") {
                    guard let r = route else { return }
                    model.unlock(secret: useRecovery ? .recoveryKey(secretText) : .password(secretText), route: r, store: store)
                    secretText = ""
                }
                .disabled(secretText.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}
