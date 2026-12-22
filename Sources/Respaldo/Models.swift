import Foundation

/// Grupo de patrones que se pueden excluir del zip porque se regeneran solos.
struct ExclusionPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String
    let patterns: [String]

    static let all: [ExclusionPreset] = [
        .init(id: "deps", name: "Dependencias",
              detail: "node_modules, .venv, venv, __pycache__, Pods",
              patterns: ["*/node_modules/*", "*/.venv/*", "*/venv/*", "*/__pycache__/*", "*/Pods/*"]),
        .init(id: "build", name: "Compilados",
              detail: ".next, dist, build, .build, target, DerivedData, .gradle",
              patterns: ["*/.next/*", "*/dist/*", "*/build/*", "*/.build/*", "*/target/*", "*/DerivedData/*", "*/.gradle/*"]),
        .init(id: "cache", name: "Cachés",
              detail: ".cache, .parcel-cache, .turbo",
              patterns: ["*/.cache/*", "*/.parcel-cache/*", "*/.turbo/*"]),
        .init(id: "system", name: "Archivos de sistema",
              detail: ".DS_Store, .Trash",
              patterns: ["*.DS_Store", "*/.Trash/*"]),
        .init(id: "git", name: "Historial git",
              detail: "carpetas .git (el historial no se puede regenerar; déjalo desactivado)",
              patterns: ["*/.git/*"]),
    ]

    static let defaultIDs: Set<String> = ["deps", "build", "cache", "system"]
}

enum RunOutcome: String, Codable {
    case ok, warning, failed, cancelled
}

enum BackupKind: String, Codable {
    case full, incremental, unchanged

    var label: String {
        switch self {
        case .full: "Completa"
        case .incremental: "Incremental"
        case .unchanged: "Sin cambios"
        }
    }
}

struct BackupRoute: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var sourcePath: String
    var enabled = true
    var presetIDs: Set<String> = ExclusionPreset.defaultIDs
    var customExclusions: [String] = []
    var encrypt = false

    var lastRun: Date?
    var lastOutcome: RunOutcome?
    var lastMessage: String?
    var lastSizeBytes: Int64?
    var lastKind: BackupKind?
    var lastFiles: Int?
    var lastDuration: Double?
    /// Motivo por el que la ruta está parada esperando que el usuario revise (cambios masivos).
    var pendingReview: String?
    /// Última prueba de restauración (reconstruir una muestra y comprobarla).
    var lastCheck: Date?
    var lastCheckMessage: String?

    var exclusionPatterns: [String] {
        let fromPresets = ExclusionPreset.all.filter { presetIDs.contains($0.id) }.flatMap(\.patterns)
        let custom = customExclusions.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return fromPresets + custom
    }
}

struct HistoryEntry: Identifiable, Codable, Hashable {
    var id = UUID()
    var date: Date
    var routeName: String
    var outcome: RunOutcome
    var message: String
    var sizeBytes: Int64?
    var kind: BackupKind?
    var files: Int?
    var duration: Double?
}

enum Frequency: String, Codable, CaseIterable, Identifiable {
    case hourly, every6h, every12h, daily, weekly
    var id: String { rawValue }

    var label: String {
        switch self {
        case .hourly: "Cada hora"
        case .every6h: "Cada 6 horas"
        case .every12h: "Cada 12 horas"
        case .daily: "Cada día"
        case .weekly: "Cada semana"
        }
    }

    /// Intervalo fijo en segundos para las frecuencias sin hora concreta.
    var interval: TimeInterval? {
        switch self {
        case .hourly: 3600
        case .every6h: 6 * 3600
        case .every12h: 12 * 3600
        case .daily, .weekly: nil
        }
    }

    var usesTimeOfDay: Bool { interval == nil }
}

extension AppSettings {
    /// Dos rutas cuyo nombre da la misma clave irían a la misma carpeta del destino (el disco no distingue mayúsculas).
    static func folderKey(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "-").precomposedStringWithCanonicalMapping.lowercased()
    }

    /// `base`, o `base 2`, `base 3`… si ya hay otra ruta con ese nombre.
    func uniqueRouteName(_ base: String) -> String {
        let taken = Set(routes.map { Self.folderKey($0.name) })
        var name = base, n = 2
        while taken.contains(Self.folderKey(name)) { name = "\(base) \(n)"; n += 1 }
        return name
    }

    /// true si una ruta ANTERIOR de la lista ya usa su carpeta: la primera sigue copiando y esta no.
    func sharesFolderWithEarlierRoute(_ id: UUID) -> Bool {
        guard let i = routes.firstIndex(where: { $0.id == id }) else { return false }
        return routes[..<i].contains { Self.folderKey($0.name) == Self.folderKey(routes[i].name) }
    }
}

struct AppSettings: Codable {
    var routes: [BackupRoute] = []
    /// nil = iCloud Drive/Respaldo
    var customDestinationPath: String?
    var frequency = Frequency.daily
    /// Minutos desde medianoche (13:00 = 780).
    var timeMinutes = 13 * 60
    /// 1 = domingo … 7 = sábado (Calendar).
    var weekday = 1
    var pauseOnBattery = true
    /// No lanzar copias programadas con red de datos limitada (p. ej. compartiendo internet del móvil).
    var pauseOnMetered = true
    /// Carpetas donde se replica todo (disco externo, NAS…). Solo se añade, nunca se borra.
    var secondaryPaths: [String] = []
    var notifyOnSuccess = false
    /// Nivel de compresión de las copias nuevas. Las ya hechas no cambian.
    var compression = Zstd.Level.balanced
    var history: [HistoryEntry] = []
    var setupDone = false

    init() {}

    /// Tolerante: un ajuste nuevo no debe invalidar el archivo guardado por versiones anteriores.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        routes = try c.decodeIfPresent([BackupRoute].self, forKey: .routes) ?? []
        customDestinationPath = try c.decodeIfPresent(String.self, forKey: .customDestinationPath)
        frequency = try c.decodeIfPresent(Frequency.self, forKey: .frequency) ?? .daily
        timeMinutes = try c.decodeIfPresent(Int.self, forKey: .timeMinutes) ?? 13 * 60
        weekday = try c.decodeIfPresent(Int.self, forKey: .weekday) ?? 1
        pauseOnBattery = try c.decodeIfPresent(Bool.self, forKey: .pauseOnBattery) ?? true
        pauseOnMetered = try c.decodeIfPresent(Bool.self, forKey: .pauseOnMetered) ?? true
        secondaryPaths = try c.decodeIfPresent([String].self, forKey: .secondaryPaths) ?? []
        notifyOnSuccess = try c.decodeIfPresent(Bool.self, forKey: .notifyOnSuccess) ?? false
        compression = try c.decodeIfPresent(Zstd.Level.self, forKey: .compression) ?? .balanced
        history = try c.decodeIfPresent([HistoryEntry].self, forKey: .history) ?? []
        setupDone = try c.decodeIfPresent(Bool.self, forKey: .setupDone) ?? !routes.isEmpty
    }
}

enum Paths {
    static let iCloudDrive = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")

    static var iCloudAvailable: Bool {
        FileManager.default.fileExists(atPath: iCloudDrive.path)
    }

    static var defaultDestination: URL { iCloudDrive.appendingPathComponent("Respaldo") }

    static var supportDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Respaldo")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var settingsFile: URL { supportDir.appendingPathComponent("settings.json") }

    /// Estado local por ruta: qué había en cada copia, para saber qué cambió desde entonces.
    static var stateDir: URL {
        let dir = supportDir.appendingPathComponent("state")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
