import XCTest
@testable import Respaldo

/// Prueba pesada con datos de verdad. Solo corre si se define RESPALDO_REAL_SRC (una carpeta con tus archivos):
///   RESPALDO_REAL_SRC=/ruta/a/carpeta swift test --filter RealDataTests
/// Hace una copia completa cifrada, la restaura entera y compara archivo a archivo con el origen; informa de tamaño, tiempos y memoria.
final class RealDataTests: XCTestCase {
    func testFullEncryptedBackupOfRealFolder() async throws {
        let path = ProcessInfo.processInfo.environment["RESPALDO_REAL_SRC"] ?? ""
        try XCTSkipIf(path.isEmpty, "define RESPALDO_REAL_SRC para esta prueba pesada")
        let env = URL(fileURLWithPath: path)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("respaldo-real-\(UUID().uuidString)")
        let dest = root.appendingPathComponent("dest"), state = root.appendingPathComponent("state"), out = root.appendingPathComponent("out")
        for d in [dest, state, out] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }

        var route = BackupRoute(name: "Real", sourcePath: env.path); route.encrypt = true
        let level: Zstd.Level = ProcessInfo.processInfo.environment["RESPALDO_LEVEL"] == "19" ? .maximum : .balanced
        var o = BackupEngine.Options(); o.compression = level
        let t0 = Date()
        let r = await BackupEngine.run(route: route, source: env, destinationRoot: dest, password: "correcta-1234",
                                       recoveryKey: RecoveryKey.generate(), stateDir: state, options: o)
        let backupTime = Date().timeIntervalSince(t0)
        print("REAL backup:", r.outcome, r.message, "archivos", r.files ?? -1, "tamaño", r.sizeBytes ?? -1, String(format: "%.1fs", backupTime))
        XCTAssertTrue(r.outcome == .ok || r.outcome == .warning, r.message)

        let routeDir = dest.appendingPathComponent("Real")
        let pts = RestoreService.points(in: routeDir, name: "Real")
        let secret = Secret.password("correcta-1234")
        let chain = try RestoreService.chain(for: try XCTUnwrap(pts.first), all: pts, dir: routeDir, secret: secret)
        let t1 = Date()
        let res = try RestoreService.restore(chain: chain, paths: nil, into: out, secret: secret)
        print("REAL restore:", res.restored, "faltan", res.missing.count, "corruptos", res.corrupt.count, String(format: "%.1fs", Date().timeIntervalSince(t1)))
        XCTAssertEqual(res.missing, []); XCTAssertEqual(res.corrupt, [])

        // Cada archivo restaurado debe ser idéntico al del origen (APFS no distingue formas Unicode del mismo nombre).
        let base = res.folder.appendingPathComponent(env.lastPathComponent).resolvingSymlinksInPath()
        var compared = 0, different: [String] = []
        for case let u as URL in try XCTUnwrap(fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey])) {
            guard (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let rel = u.resolvingSymlinksInPath().path.dropFirst(base.path.count)
            compared += 1
            if !fm.contentsEqual(atPath: u.path, andPath: env.path + rel) { different.append(String(rel)) }
        }
        print("REAL comparados:", compared, "distintos:", different.count)
        XCTAssertEqual(different, [])
        XCTAssertEqual(compared, r.files)
    }
}
