import XCTest
import CryptoKit
@testable import Respaldo

final class RespaldoTests: XCTestCase {
    var root: URL!
    var state: URL!
    var dest: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-test-\(UUID().uuidString)")
        state = root.appendingPathComponent("state")
        dest = root.appendingPathComponent("dest")
        for d in [root!, state!, dest!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func randomFile(_ name: String, bytes: Int) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        return url
    }

    /// Huella de todo el árbol (rutas + contenido) para comprobar que no se toca el origen.
    private func fingerprint(_ dir: URL) throws -> String {
        let fm = FileManager.default
        var hasher = SHA256()
        let files = (fm.enumerator(atPath: dir.path)?.allObjects as? [String] ?? []).sorted()
        for f in files {
            hasher.update(data: Data(f.utf8))
            var isDir: ObjCBool = false
            fm.fileExists(atPath: dir.appendingPathComponent(f).path, isDirectory: &isDir)
            if !isDir.boolValue { hasher.update(data: try Data(contentsOf: dir.appendingPathComponent(f))) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func makeSource() throws -> URL {
        let src = root.appendingPathComponent("Proyecto")
        let fm = FileManager.default
        try fm.createDirectory(at: src.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("importante".utf8).write(to: src.appendingPathComponent("src/main.txt"))
        try Data("regenerable".utf8).write(to: src.appendingPathComponent("node_modules/pkg/index.js"))
        try Data("x".utf8).write(to: src.appendingPathComponent(".DS_Store"))
        return src
    }

    private func run(_ route: BackupRoute, password: String? = nil, force: Bool = false,
                     control: RunControl = RunControl()) async -> BackupResult {
        var o = BackupEngine.Options()
        o.force = force
        return await BackupEngine.run(route: route, source: URL(fileURLWithPath: route.sourcePath), destinationRoot: dest,
                                      password: password, stateDir: state, options: o, control: control)
    }

    private func routeFiles(_ name: String = "Proyecto") throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dest.appendingPathComponent(name).path).sorted()
    }

    /// Nombres de los archivos de una copia `.tar.zst` sin cifrar.
    private func archiveMembers(_ file: URL) throws -> [String] {
        var names: [String] = []
        let reader = TarReader { if $0.type == UInt8(ascii: "0") { names.append($0.name) } }
        try ArchiveIO.decodeTar(file: file, secret: nil, into: reader)
        return names
    }

    // MARK: Cifrado

    func testRoundTripMultiChunk() throws {
        let plain = try randomFile("plain.bin", bytes: Crypto.chunkSize * 2 + 12345)
        let enc = root.appendingPathComponent("plain.enc")
        let dec = root.appendingPathComponent("dec.bin")
        try Crypto.encrypt(input: plain, output: enc, password: "correcta-1234")
        try Crypto.decrypt(input: enc, output: dec, password: "correcta-1234")
        XCTAssertEqual(try Data(contentsOf: plain), try Data(contentsOf: dec))
    }

    func testEmptyFileRoundTrip() throws {
        let plain = try randomFile("empty.bin", bytes: 0)
        let enc = root.appendingPathComponent("e.enc")
        let dec = root.appendingPathComponent("e.out")
        try Crypto.encrypt(input: plain, output: enc, password: "correcta-1234")
        try Crypto.decrypt(input: enc, output: dec, password: "correcta-1234")
        XCTAssertEqual(try Data(contentsOf: dec).count, 0)
    }

    func testWrongPasswordFailsAndLeavesNoOutput() throws {
        let plain = try randomFile("p.bin", bytes: 5000)
        let enc = root.appendingPathComponent("p.enc")
        let dec = root.appendingPathComponent("p.out")
        try Crypto.encrypt(input: plain, output: enc, password: "correcta-1234")
        XCTAssertThrowsError(try Crypto.decrypt(input: enc, output: dec, password: "otra-clave-99"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dec.path))
    }

    func testTruncatedFileIsRejected() throws {
        let plain = try randomFile("t.bin", bytes: Crypto.chunkSize + 100)
        let enc = root.appendingPathComponent("t.enc")
        try Crypto.encrypt(input: plain, output: enc, password: "correcta-1234")
        let full = try Data(contentsOf: enc)
        let cut = Crypto.headerLength + 4 + Crypto.chunkSize + 16
        let truncated = root.appendingPathComponent("t-cut.enc")
        try full.prefix(cut).write(to: truncated)
        XCTAssertThrowsError(try Crypto.decrypt(input: truncated, output: root.appendingPathComponent("t.out"), password: "correcta-1234"))
    }

    func testVerifyDetectsMatch() throws {
        let plain = try randomFile("v.bin", bytes: 20_000)
        let enc = root.appendingPathComponent("v.enc")
        try Crypto.encrypt(input: plain, output: enc, password: "correcta-1234")
        let digest = try Crypto.sha256(of: plain)
        XCTAssertTrue(try Crypto.verify(encrypted: enc, password: "correcta-1234", matches: digest))
    }

    func testPlainArchiveIsRecognisedInsteadOfAskingForPassword() async throws {
        let src = try makeSource()
        let r = await run(BackupRoute(name: "Proyecto", sourcePath: src.path))
        XCTAssertEqual(r.outcome, .ok, r.message)
        let zip = try XCTUnwrap(routeFiles().first { $0.hasSuffix(".tar.zst") })
        let url = dest.appendingPathComponent("Proyecto/" + zip)
        XCTAssertEqual(Crypto.kind(of: url), .plainArchive)
        XCTAssertThrowsError(try Crypto.decrypt(input: url, output: root.appendingPathComponent("x.zip"), password: "lo-que-sea")) { e in
            guard case Crypto.CryptoError.notEncrypted = e else { return XCTFail("error inesperado: \(e)") }
        }
    }

    // MARK: Motor

    func testFullBackupIsVerifiedExcludesAndLeavesSourceUntouched() async throws {
        let src = try makeSource()
        let before = try fingerprint(src)

        let r = await run(BackupRoute(name: "Proyecto", sourcePath: src.path))
        XCTAssertEqual(r.outcome, .ok, r.message)
        XCTAssertEqual(r.kind, .full)
        XCTAssertEqual(r.files, 1)
        XCTAssertEqual(try fingerprint(src), before, "El origen no debe cambiar")

        let files = try routeFiles()
        XCTAssertEqual(files.count, 2, "un archivo y su manifiesto, sin restos .partial: \(files)")
        let names = try archiveMembers(dest.appendingPathComponent("Proyecto/" + files.first { $0.hasSuffix(".tar.zst") }!))
        XCTAssertEqual(names, ["Proyecto/src/main.txt"])
    }

    func testSecondRunWithoutChangesWritesNothing() async throws {
        let src = try makeSource()
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        _ = await run(route)
        let before = try routeFiles()
        let r = await run(route)
        XCTAssertEqual(r.outcome, .ok)
        XCTAssertEqual(r.kind, .unchanged)
        XCTAssertEqual(try routeFiles(), before)
    }

    func testIncrementalOnlyContainsWhatChanged() async throws {
        let src = try makeSource()
        for i in 0..<60 { try Data("f\(i)".utf8).write(to: src.appendingPathComponent("src/f\(i).txt")) }
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        let first = await run(route)
        XCTAssertEqual(first.kind, .full)

        // mtime distinto: pasa un segundo para no depender de la resolución del sistema de archivos
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try Data("cambiado".utf8).write(to: src.appendingPathComponent("src/f7.txt"))
        try Data("nuevo".utf8).write(to: src.appendingPathComponent("src/nuevo.txt"))

        let second = await run(route)
        XCTAssertEqual(second.outcome, .ok, second.message)
        XCTAssertEqual(second.kind, .incremental)
        XCTAssertEqual(second.files, 2)

        let inc = try XCTUnwrap(routeFiles().first { $0.hasSuffix("_inc.tar.zst") })
        let names = try archiveMembers(dest.appendingPathComponent("Proyecto/" + inc)).sorted()
        XCTAssertEqual(names, ["Proyecto/src/f7.txt", "Proyecto/src/nuevo.txt"])
    }

    func testMassiveChangeIsHeldForReviewAndNothingIsWritten() async throws {
        let src = try makeSource()
        for i in 0..<80 { try Data("f\(i)".utf8).write(to: src.appendingPathComponent("src/f\(i).txt")) }
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        _ = await run(route)
        let before = try routeFiles()

        try await Task.sleep(nanoseconds: 1_100_000_000)
        for i in 0..<80 { try Data("cifrado\(i)".utf8).write(to: src.appendingPathComponent("src/f\(i).txt.locked")) }
        for i in 0..<80 { try FileManager.default.removeItem(at: src.appendingPathComponent("src/f\(i).txt")) }

        let held = await run(route)
        XCTAssertNotNil(held.review)
        XCTAssertEqual(try routeFiles(), before, "No debe escribir nada hasta que el usuario confirme")

        let forced = await run(route, force: true)
        XCTAssertNil(forced.review)
        XCTAssertNotEqual(try routeFiles(), before)
    }

    func testBackupNeverDeletesPreviousCopies() async throws {
        let src = try makeSource()
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        let dir = dest.appendingPathComponent("Proyecto")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = dir.appendingPathComponent("Proyecto_2020-01-01_0000_full.zip")
        try Data("antigua".utf8).write(to: old)

        var opts = BackupEngine.Options()
        opts.incremental = false   // fuerza una copia completa cada vez
        for _ in 0..<3 {
            let r = await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: nil, stateDir: state, options: opts)
            XCTAssertEqual(r.outcome, .ok, r.message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "La copia antigua debe seguir ahí")
        XCTAssertEqual(try routeFiles().count, 1 + 3 * 2, "antigua + 3 × (zip + manifiesto), sin sobrescribir ninguna")
    }

    func testWeirdFileNamesSurviveRoundTrip() async throws {
        let src = try makeSource()
        for name in ["a[1].txt", "ñandú *?.txt", "con espacios  dobles.txt", "-guion.txt"] {
            try Data(name.utf8).write(to: src.appendingPathComponent("src/" + name))
        }
        let r = await run(BackupRoute(name: "Proyecto", sourcePath: src.path))
        XCTAssertEqual(r.outcome, .ok, r.message)
        XCTAssertEqual(r.files, 5)
    }

    func testEncryptedBackupDecryptsToValidArchive() async throws {
        let src = try makeSource()
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        route.encrypt = true

        let noPass = await run(route)
        XCTAssertEqual(noPass.outcome, .failed)

        let r = await run(route, password: "correcta-1234")
        XCTAssertEqual(r.outcome, .ok, r.message)
        let enc = dest.appendingPathComponent("Proyecto/" + (try XCTUnwrap(routeFiles().first { $0.hasSuffix(".tar.zst.enc") })))
        XCTAssertEqual(Crypto.kind(of: enc), .encrypted)
        XCTAssertTrue(try routeFiles().contains { $0.hasSuffix(".manifest.json.enc") }, "El manifiesto también va cifrado")

        let out = root.appendingPathComponent("restored.tar.zst")
        try Crypto.decrypt(input: enc, output: out, password: "correcta-1234")
        XCTAssertEqual(try archiveMembers(out), ["Proyecto/src/main.txt"])
    }

    func testCancelBeforeStartStopsCleanlyAndWritesNothing() async throws {
        let src = try makeSource()
        let control = RunControl()
        control.cancel(.user)
        let r = await run(BackupRoute(name: "Proyecto", sourcePath: src.path), control: control)
        XCTAssertEqual(r.outcome, .cancelled)
        XCTAssertTrue(try routeFiles().isEmpty)
    }

    func testMissingSourceFailsCleanly() async {
        let route = BackupRoute(name: "X", sourcePath: root.appendingPathComponent("no-existe").path)
        let r = await run(route)
        XCTAssertEqual(r.outcome, .failed)
    }

    // MARK: Horario

    func testFrequencyHelpers() {
        XCTAssertNil(Frequency.daily.interval)
        XCTAssertTrue(Frequency.daily.usesTimeOfDay)
        XCTAssertEqual(Frequency.every6h.interval, 21_600)
    }

    func testSettingsDecodeToleratesMissingKeys() throws {
        let old = #"{"routes":[],"intervalHours":24,"notifyOnSuccess":true}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(AppSettings.self, from: old)
        XCTAssertEqual(s.frequency, .daily)
        XCTAssertEqual(s.timeMinutes, 13 * 60)
        XCTAssertTrue(s.pauseOnBattery)
    }
}
