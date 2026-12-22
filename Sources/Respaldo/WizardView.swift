import SwiftUI

/// Asistente de primera vez: 1) qué copiar, 2) a dónde, 3) contraseña.
struct WizardView: View {
    @EnvironmentObject var store: Store
    @State private var step = 1
    @State private var password = ""
    @State private var confirm = ""
    @State private var iCloudCheck = 0   // fuerza a releer si iCloud Drive ya está activo

    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let quick = [("Escritorio", "Desktop", "menubar.dock.rectangle"),
                         ("Descargas", "Downloads", "arrow.down.circle"),
                         ("Documentos", "Documents", "doc.text")]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            progress
            Group {
                switch step {
                case 1: whatStep
                case 2: whereStep
                default: passwordStep
                }
            }
            Spacer(minLength: 0)
            buttons
        }
        .padding(24)
        .frame(width: 460, height: 440)
    }

    // MARK: Cabecera

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(1...3, id: \.self) { n in
                Capsule()
                    .fill(n <= step ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(height: 4)
            }
        }
        .overlay(alignment: .topLeading) {
            Text("Paso \(step) de 3").font(.caption).foregroundStyle(.secondary).offset(y: 10)
        }
        .padding(.bottom, 14)
    }

    // MARK: Paso 1

    private var whatStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("¿Qué quieres copiar?", "Marca las carpetas que no quieres perder.")
            ForEach(quick, id: \.1) { label, folder, icon in
                let path = home.appendingPathComponent(folder).path
                Toggle(isOn: Binding(
                    get: { store.settings.routes.contains { $0.sourcePath == path } },
                    set: { on in
                        if on { store.addRoute(url: URL(fileURLWithPath: path)) } else { store.removeRoute(path: path) }
                    })) {
                    Label(label, systemImage: icon)
                }
                .toggleStyle(.checkbox)
            }
            let others = store.settings.routes.filter { r in !quick.contains { home.appendingPathComponent($0.1).path == r.sourcePath } }
            ForEach(others) { r in
                HStack {
                    Label(r.name, systemImage: "folder")
                    Spacer()
                    Button { store.removeRoute(path: r.sourcePath) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            Button("Añadir otra carpeta…") { pickFolders() }
        }
    }

    // MARK: Paso 2

    private var whereStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("¿A dónde van las copias?", "Se guardan como copias con fecha; no se sincronizan ni se borran.")
            let custom = store.settings.customDestinationPath
            DestinationCard(selected: custom == nil, icon: "icloud", title: "iCloud Drive",
                            detail: Paths.iCloudAvailable
                                ? "Activado en este Mac. Carpeta «Respaldo»."
                                : "No está activado todavía. Puedes seguir y activarlo después; las copias esperarán.") {
                store.settings.customDestinationPath = nil
            }
            if custom == nil && !Paths.iCloudAvailable {
                HStack {
                    Button("Abrir Ajustes de iCloud") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings")!)
                    }
                    Button("Ya lo he activado") { iCloudCheck += 1 }
                }
                .font(.callout)
            }
            DestinationCard(selected: custom != nil, icon: "externaldrive", title: "Otra carpeta o disco",
                            detail: custom ?? "Un disco externo, una unidad de red o cualquier carpeta.") {
                pickDestination()
            }
        }
        .id(iCloudCheck)
    }

    // MARK: Paso 3

    private var passwordMismatch: Bool { !confirm.isEmpty && password != confirm }
    private var passwordValid: Bool { password.count >= 8 && password == confirm }

    private var passwordStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("Protege las copias con contraseña", "Así nadie que acceda a iCloud o al disco podrá leerlas.")
            SecureField("Contraseña (mínimo 8 caracteres)", text: $password)
            SecureField("Repite la contraseña", text: $confirm)
            if passwordMismatch { Text("Las contraseñas no coinciden.").font(.caption).foregroundStyle(.red) }
            Label("Si la pierdes, no podrás recuperar las copias. Apúntala en un lugar seguro.",
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
        }
    }

    // MARK: Navegación

    private var buttons: some View {
        HStack {
            if step > 1 { Button("Atrás") { step -= 1 } }
            if step == 3 {
                Button("Continuar sin contraseña") { store.finishSetup(password: nil) }
                    .buttonStyle(.link)
            }
            Spacer()
            if step < 3 {
                Button("Siguiente") { step += 1 }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(step == 1 && store.settings.routes.isEmpty)
            } else {
                Button("Terminar y copiar") { store.finishSetup(password: password) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!passwordValid)
            }
        }
    }

    private func title(_ t: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(.title2.bold())
            Text(sub).foregroundStyle(.secondary)
        }
    }

    private func pickFolders() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Añadir"
        if p.runModal() == .OK { p.urls.forEach(store.addRoute) }
    }

    private func pickDestination() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Usar aquí"
        if p.runModal() == .OK, let url = p.url { store.settings.customDestinationPath = url.path }
    }
}

private struct DestinationCard: View {
    let selected: Bool
    let icon: String
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title2).frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.accentColor.opacity(0.1) : Color.secondary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.accentColor : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }
}
