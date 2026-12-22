import XCTest
@testable import Respaldo

final class RestoreTests: XCTestCase {
    var root: URL!, state: URL!, dest: URL!, out: URL!, src: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-rtest-\(UUID().uuidString)")
        state = root.appendingPathComponent("state"); dest = root.appendingPathComponent("dest")
        out = root.appendingPathComponent("out"); src = root.appendingPathComponent("Proyecto")
        for d in [state!, dest!, out!, src.appendingPathComponent("src")] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ rel: String, _ text: String) throws {
        let u = src.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }

    private func read(_ folder: URL, _ rel: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent("Proyecto/" + rel), encoding: .utf8)
    }

    private func backup(_ route: BackupRoute, password: String? = nil, recovery: String? = nil) async -> BackupResult {
        await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: password, recoveryKey: recovery, stateDir: state)
    }

    private var routeDir: URL { dest.appendingPathComponent("Proyecto") }

    private func chain(_ p: RestorePoint, secret: Secret? = nil) throws -> RestoreService.Chain {
        try RestoreService.chain(for: p, all: RestoreService.points(in: routeDir, name: "Proyecto"), dir: routeDir, secret: secret)
    }

    // MARK: Cambios de cifrado

    func testChangingPasswordOrEncryptionStartsANewFullBackup() async throws {
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        route.encrypt = true
        try write("src/a.txt", "uno")
        try write("src/fijo.txt", String(repeating: "x", count: 4096))   // para que un cambio pequeño sea incremental
        _ = await backup(route, password: "primera-1234")

        try write("src/a.txt", "dos, más largo")
        let same = await backup(route, password: "primera-1234")
        XCTAssertEqual(same.kind, .incremental)

        try write("src/a.txt", "tres, todavía más largo")
        let changed = await backup(route, password: "segunda-1234")
        XCTAssertEqual(changed.kind, .full)

        route.encrypt = false
        try write("src/a.txt", "cuatro, aún bastante más largo")
        let plain = await backup(route)
        XCTAssertEqual(plain.kind, .full)
        let latest = try XCTUnwrap(RestoreService.points(in: routeDir, name: "Proyecto").first)
        let restored = try RestoreService.restore(chain: chain(latest), paths: nil, into: out, secret: nil)
        XCTAssertEqual(read(restored.folder, "src/a.txt"), "cuatro, aún bastante más largo")
    }

    func testRecoveryKeyAppearingLaterStartsANewFullBackup() async throws {
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        route.encrypt = true
        try write("src/a.txt", "uno")
        try write("src/fijo.txt", String(repeating: "x", count: 4096))
        _ = await backup(route, password: "primera-1234")

        try write("src/a.txt", "dos, más largo")
        let key = RecoveryKey.generate()
        let second = await backup(route, password: "primera-1234", recovery: key)
        XCTAssertEqual(second.kind, .full)
        let latest = try XCTUnwrap(RestoreService.points(in: routeDir, name: "Proyecto").first)
        XCTAssertNoThrow(try chain(latest, secret: .recoveryKey(key)))
    }

    // MARK: Nombres de ruta

    func testRoutesNeverShareADestinationFolder() {
        var s = AppSettings()
        s.routes.append(BackupRoute(name: s.uniqueRouteName("Fotos"), sourcePath: "/a/Fotos"))
        s.routes.append(BackupRoute(name: s.uniqueRouteName("fotos"), sourcePath: "/b/fotos"))
        XCTAssertEqual(s.routes.map(\.name), ["Fotos", "fotos 2"])
        XCTAssertFalse(s.sharesFolderWithEarlierRoute(s.routes[1].id))

        s.routes[1].name = "FOTOS"   // renombrada a mano en Ajustes
        XCTAssertFalse(s.sharesFolderWithEarlierRoute(s.routes[0].id), "la primera sigue copiando")
        XCTAssertTrue(s.sharesFolderWithEarlierRoute(s.routes[1].id))
    }

    // MARK: Clave de recuperación

    func testRecoveryKeyFormatAndRoundTrip() throws {
        let k = RecoveryKey.generate()
        XCTAssertEqual(k.count, 8 * 4 + 7)
        XCTAssertEqual(k.split(separator: "-").count, 8)
        let bytes = try XCTUnwrap(RecoveryKey.bytes(from: k))
        XCTAssertEqual(bytes.count, 20)
        XCTAssertEqual(RecoveryKey.bytes(from: k.lowercased().replacingOccurrences(of: "-", with: " ")), bytes, "tolera minúsculas y espacios")
        XCTAssertNil(RecoveryKey.bytes(from: "corta"))
        XCTAssertNotEqual(RecoveryKey.generate(), RecoveryKey.generate())
    }

    func testPasswordOrRecoveryKeyOpensTheFile() throws {
        let plain = root.appendingPathComponent("p.bin"); try Data("secreto".utf8).write(to: plain)
        let enc = root.appendingPathComponent("p.enc")
        let key = RecoveryKey.generate()
        try Crypto.encrypt(input: plain, output: enc, password: "correcta-1234", recoveryKey: key)

        for (i, secret) in [Secret.password("correcta-1234"), .recoveryKey(key), .recoveryKey(key.lowercased())].enumerated() {
            let o = root.appendingPathComponent("o\(i)")
            try Crypto.decrypt(input: enc, output: o, secret: secret)
            XCTAssertEqual(try String(contentsOf: o, encoding: .utf8), "secreto")
        }
        XCTAssertThrowsError(try Crypto.decrypt(input: enc, output: root.appendingPathComponent("x1"), secret: .password("mala-clave-99")))
        XCTAssertThrowsError(try Crypto.decrypt(input: enc, output: root.appendingPathComponent("x2"), secret: .recoveryKey(RecoveryKey.generate()))) { e in
            guard case Crypto.CryptoError.wrongRecoveryKey = e else { return XCTFail("\(e)") }
        }
        XCTAssertThrowsError(try Crypto.decrypt(input: enc, output: root.appendingPathComponent("x3"), secret: .recoveryKey("no-valida"))) { e in
            guard case Crypto.CryptoError.invalidRecoveryKey = e else { return XCTFail("\(e)") }
        }
    }

    func testFileWithoutRecoveryKeyOnlyOpensWithPassword() throws {
        let plain = root.appendingPathComponent("p.bin"); try Data("x".utf8).write(to: plain)
        let enc = root.appendingPathComponent("p.enc")
        try Crypto.encrypt(input: plain, output: enc, password: "correcta-1234")
        XCTAssertThrowsError(try Crypto.decrypt(input: enc, output: root.appendingPathComponent("o"), secret: .recoveryKey(RecoveryKey.generate())))
        XCTAssertNoThrow(try Crypto.decrypt(input: enc, output: root.appendingPathComponent("o2"), password: "correcta-1234"))
    }

    // MARK: Restaurar

    func testRestoreEachPointOfAChain() async throws {
        try write("src/a.txt", "a-v1"); try write("src/b.txt", "b-v1"); try write("src/borrar.txt", "adiós")
        for i in 0..<60 { try write("src/relleno\(i).txt", "r\(i)") }   // para que no salte la alerta de cambios masivos
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        let r1 = await backup(route); XCTAssertEqual(r1.kind, .full, r1.message)

        try await Task.sleep(nanoseconds: 1_100_000_000)
        try write("src/a.txt", "a-v2"); try write("src/nuevo.txt", "nuevo")
        try FileManager.default.removeItem(at: src.appendingPathComponent("src/borrar.txt"))
        let r2 = await backup(route); XCTAssertEqual(r2.kind, .incremental, r2.message)

        let points = RestoreService.points(in: routeDir, name: "Proyecto")
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[0].kind, .incremental); XCTAssertEqual(points[1].kind, .full)

        // Punto más reciente: versión nueva, archivo nuevo, y el borrado NO aparece.
        let latest = try RestoreService.restore(chain: chain(points[0]), paths: nil, into: out, secret: nil)
        XCTAssertTrue(latest.missing.isEmpty)
        XCTAssertEqual(read(latest.folder, "src/a.txt"), "a-v2")
        XCTAssertEqual(read(latest.folder, "src/b.txt"), "b-v1")
        XCTAssertEqual(read(latest.folder, "src/nuevo.txt"), "nuevo")
        XCTAssertNil(read(latest.folder, "src/borrar.txt"))

        // Punto antiguo: versión original y el archivo que luego se borró.
        let old = try RestoreService.restore(chain: chain(points[1]), paths: nil, into: out, secret: nil)
        XCTAssertEqual(read(old.folder, "src/a.txt"), "a-v1")
        XCTAssertEqual(read(old.folder, "src/borrar.txt"), "adiós")
        XCTAssertNil(read(old.folder, "src/nuevo.txt"))
        XCTAssertNotEqual(latest.folder, old.folder, "cada restauración va a una carpeta nueva")
    }

    func testRestoreOnlySelectedFilesAndNeverOverwrites() async throws {
        try write("src/a.txt", "a"); try write("src/b.txt", "b")
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        _ = await backup(route)
        let p = try XCTUnwrap(RestoreService.points(in: routeDir, name: "Proyecto").first)
        let c = try chain(p)
        let one = try RestoreService.restore(chain: c, paths: ["src/b.txt"], into: out, secret: nil)
        XCTAssertEqual(one.restored, 1)
        XCTAssertEqual(read(one.folder, "src/b.txt"), "b")
        XCTAssertNil(read(one.folder, "src/a.txt"))
        let again = try RestoreService.restore(chain: c, paths: ["src/b.txt"], into: out, secret: nil)
        XCTAssertNotEqual(one.folder, again.folder)
    }

    func testRestoreWeirdNames() async throws {
        let names = ["a[1].txt", "ñandú *?.txt", "back\\slash.txt", "doble  espacio.txt"]
        for n in names { try write("src/" + n, n) }
        _ = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path))
        let p = try XCTUnwrap(RestoreService.points(in: routeDir, name: "Proyecto").first)
        let r = try RestoreService.restore(chain: chain(p), paths: nil, into: out, secret: nil)
        XCTAssertTrue(r.missing.isEmpty, "\(r.missing)")
        for n in names { XCTAssertEqual(read(r.folder, "src/" + n), n) }
    }

    func testEncryptedChainRestoresWithPasswordAndWithRecoveryKey() async throws {
        for i in 0..<60 { try write("src/f\(i).txt", "f\(i)") }
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path); route.encrypt = true
        let key = RecoveryKey.generate()
        _ = await backup(route, password: "correcta-1234", recovery: key)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try write("src/f3.txt", "cambiado")
        let r = await backup(route, password: "correcta-1234", recovery: key)
        XCTAssertEqual(r.kind, .incremental, r.message)

        let p = try XCTUnwrap(RestoreService.points(in: routeDir, name: "Proyecto").first)
        XCTAssertTrue(p.encrypted)
        XCTAssertThrowsError(try chain(p), "sin clave no se puede leer el manifiesto")

        for secret in [Secret.password("correcta-1234"), .recoveryKey(key)] {
            let res = try RestoreService.restore(chain: chain(p, secret: secret), paths: nil, into: out, secret: secret)
            XCTAssertEqual(read(res.folder, "src/f3.txt"), "cambiado")
            XCTAssertEqual(read(res.folder, "src/f4.txt"), "f4")
        }
        XCTAssertThrowsError(try chain(p, secret: .password("mala-clave-99")))
    }

    func testSampleCheckPassesOnHealthyChainAndFailsWhenAnArchiveIsMissing() async throws {
        for i in 0..<10 { try write("src/f\(i).txt", "contenido \(i)") }
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        _ = await backup(route)
        let report = try XCTUnwrap(try RestoreService.sampleCheck(routeDir: routeDir, name: "Proyecto", secret: nil))
        XCTAssertEqual(report.checked, 5)

        // Si desaparece el zip de la cadena, la prueba debe fallar y decirlo.
        let zip = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: routeDir.path).first { $0.hasSuffix(".tar.zst") })
        try FileManager.default.moveItem(at: routeDir.appendingPathComponent(zip), to: root.appendingPathComponent("movido.tar.zst"))
        XCTAssertThrowsError(try RestoreService.sampleCheck(routeDir: routeDir, name: "Proyecto", secret: nil))
    }

    func testPointsParsesIdsWithSuffix() throws {
        let dir = routeDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in ["Proyecto_2026-10-25_1900.manifest.json", "Proyecto_2026-10-25_1900-2.manifest.json",
                  "Proyecto_2026-10-25_1900_full.zip", "Proyecto_viejo_2026-10-25_1900.manifest.json", "otra.txt"] {
            try Data().write(to: dir.appendingPathComponent(f))
        }
        let pts = RestoreService.points(in: dir, name: "Proyecto")
        XCTAssertEqual(pts.map(\.id).sorted(), ["2026-10-25_1900", "2026-10-25_1900-2"])
        XCTAssertEqual(pts.first { $0.id == "2026-10-25_1900" }?.kind, .full)
    }
}
