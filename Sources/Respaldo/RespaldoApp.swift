import SwiftUI

@main
struct RespaldoApp: App {
    @StateObject private var store = Store()

    init() {
        // Una sola instancia: si ya hay otra, la traemos al frente en lugar de cerrarnos en silencio.
        if let id = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .filter { $0 != NSRunningApplication.current }
            if let existing = others.first {
                existing.activate()
                exit(0)
            }
        }
    }

    var body: some Scene {
        // Ventana principal: siempre hay una forma visible de abrir la app, aunque macOS oculte el icono de la barra de menú.
        Window("Respaldo", id: "main") {
            MenuView(inWindow: true).environmentObject(store)
                .sheet(item: Binding(get: { store.recoveryKeyToShow.map(RecoveryKeyItem.init) },
                                     set: { if $0 == nil { store.recoveryKeyToShow = nil } })) { item in
                    RecoveryKeySheet(key: item.key).environmentObject(store)
                }
        }
        .windowResizability(.contentSize)

        Window("Restaurar", id: "restore") {
            RestoreView().environmentObject(store)
        }
        .defaultSize(width: 660, height: 580)
        .defaultLaunchBehavior(.suppressed)   // solo se abre cuando la pides

        MenuBarExtra("Respaldo", systemImage: menuSymbol) {
            MenuView(inWindow: false).environmentObject(store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView().environmentObject(store)
        }
    }

    private var menuSymbol: String {
        if !store.running.isEmpty { return "arrow.triangle.2.circlepath" }
        if store.settings.routes.contains(where: { $0.enabled && $0.lastOutcome == .failed }) {
            return "exclamationmark.triangle.fill"
        }
        return "externaldrive.badge.checkmark"
    }
}

private struct RecoveryKeyItem: Identifiable {
    let key: String
    var id: String { key }
}
