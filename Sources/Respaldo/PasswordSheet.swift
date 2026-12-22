import SwiftUI

/// Poner o cambiar la contraseña de cifrado.
struct PasswordSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var password = ""
    @State private var confirm = ""
    @State private var encryptRoutes = true

    private var mismatch: Bool { !confirm.isEmpty && password != confirm }
    private var valid: Bool { password.count >= 8 && password == confirm }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(store.hasPassword ? "Cambiar contraseña" : "Poner contraseña").font(.title3.bold())
            Text("Las copias nuevas se cifrarán con ella. Las que ya existen siguen necesitando la contraseña con la que se hicieron.")
                .font(.callout).foregroundStyle(.secondary)
            SecureField("Contraseña (mínimo 8 caracteres)", text: $password)
            SecureField("Repite la contraseña", text: $confirm)
            if mismatch { Text("Las contraseñas no coinciden.").font(.caption).foregroundStyle(.red) }
            Toggle("Cifrar todas mis carpetas", isOn: $encryptRoutes)
            Label("Si la pierdes, no podrás recuperar las copias cifradas. Apúntala en un lugar seguro.",
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }
                Button("Guardar") {
                    store.setPassword(password, encryptRoutes: encryptRoutes)
                    if store.recoveryKeyToShow != nil {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "main")   // la clave de recuperación se enseña en la ventana principal
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(22)
        .frame(width: 420)
    }
}

/// Se enseña una sola vez al crear la clave de recuperación; no se cierra hasta confirmar que está guardada.
struct RecoveryKeySheet: View {
    @EnvironmentObject var store: Store
    let key: String
    @State private var saved = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Guarda tu clave de recuperación", systemImage: "key.fill").font(.title3.bold())
            Text("Si algún día olvidas la contraseña, esta clave es lo único que abrirá tus copias cifradas. Respaldo no puede recuperarla por ti.")
                .font(.callout).foregroundStyle(.secondary)

            Text(key)
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.12)))

            HStack {
                Button(copied ? "Copiada ✓" : "Copiar") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(key, forType: .string)
                    copied = true
                }
                Button("Guardar en un archivo…") { saveToFile() }
                Button("Imprimir…") { printKey() }
            }

            Label("Guárdala fuera de este Mac: en un gestor de contraseñas o impresa. Si se rompe el Mac, la necesitarás.",
                  systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)

            Toggle("Ya la he guardado en un lugar seguro", isOn: $saved)
            HStack {
                Spacer()
                Button("Continuar") { store.recoveryKeyToShow = nil }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!saved)
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled()
    }

    private func saveToFile() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "Respaldo - clave de recuperación.txt"
        p.canCreateDirectories = true
        guard p.runModal() == .OK, let url = p.url else { return }
        let text = "Respaldo — clave de recuperación\n\n\(key)\n\nGuarda este archivo FUERA de tu Mac. Quien tenga esta clave puede abrir tus copias cifradas.\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func printKey() {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
        view.string = "Respaldo — clave de recuperación\n\n\(key)\n\nGuarda esta hoja en un lugar seguro, fuera del Mac."
        view.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        NSPrintOperation(view: view).run()
    }
}
