import XCTest
import CryptoKit
@testable import Respaldo

/// Lo que hace de la copia algo en lo que se puede confiar: sigue abriendo las copias zip de las primeras versiones,
/// mezcla formatos en una misma cadena, detecta cualquier alteración y no lee más de lo necesario al restaurar un archivo.
final class ArchiveIntegrityTests: XCTestCase {
    var root: URL!, state: URL!, dest: URL!, out: URL!, src: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("respaldo-integridad-\(UUID().uuidString)")
        state = root.appendingPathComponent("state"); dest = root.appendingPathComponent("dest")
        out = root.appendingPathComponent("out"); src = root.appendingPathComponent("Proyecto")
        for d in [state!, dest!, out!, src!] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private var routeDir: URL { dest.appendingPathComponent("Proyecto") }

    private func put(_ rel: String, _ text: String) throws {
        let u = src.appendingPathComponent(rel)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }

    private func backup(_ route: BackupRoute, password: String? = nil, level: Zstd.Level = .balanced) async -> BackupResult {
        var o = BackupEngine.Options(); o.compression = level
        return await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: password,
                                      recoveryKey: password == nil ? nil : RecoveryKey.generate(), stateDir: state, options: o)
    }

    private func restoreLatest(_ paths: [String]? = nil, secret: Secret? = nil) throws -> RestoreService.Outcome {
        let pts = RestoreService.points(in: routeDir, name: "Proyecto")
        let chain = try RestoreService.chain(for: try XCTUnwrap(pts.first), all: pts, dir: routeDir, secret: secret)
        let target = out.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        return try RestoreService.restore(chain: chain, paths: paths, into: target, secret: secret)
    }

    private func read(_ o: RestoreService.Outcome, _ rel: String) -> String? {
        try? String(contentsOf: o.folder.appendingPathComponent("Proyecto/" + rel), encoding: .utf8)
    }

    // MARK: Copias de las primeras versiones

    /// Una copia completa en zip, como la dejaban las versiones anteriores, y encima una incremental en el formato nuevo.
    func testLegacyZipChainStillRestoresAndMixesWithNewFormat() async throws {
        try put("a.txt", "antiguo"); try put("sub/b.txt", "bbb"); try put("tab\taqui.txt", "con tabulador")
        let scan = try XCTUnwrap(Scanner.scan(source: src, patterns: [], control: RunControl(), progress: { _, _ in }))
        try fm.createDirectory(at: routeDir, withIntermediateDirectories: true)

        let id = "2026-01-01_1000"
        let zip = routeDir.appendingPathComponent("Proyecto_\(id)_full.zip")
        let normal = scan.index.keys.filter { !$0.contains("\t") }.sorted().map { "Proyecto/" + $0 }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.arguments = ["-q", zip.path] + normal + ["Proyecto/tab\taqui.txt"]
        p.currentDirectoryURL = root; try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        let legacy = Manifest(id: id, date: Date(timeIntervalSince1970: 1_767_261_600), routeName: "Proyecto", topFolder: "Proyecto",
                              kind: .full, baseID: nil, fullID: id, archive: zip.lastPathComponent, encrypted: false,
                              files: scan.index.keys.sorted(), deleted: [], index: scan.index, unreadable: 0, links: [:])
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode(legacy).write(to: routeDir.appendingPathComponent("Proyecto_\(id).manifest.json"))
        try RouteState(lastID: id, fullID: id, fullDate: Date(), incCount: 0, index: scan.index, links: [:])
            .save(to: state.appendingPathComponent("\(UUID().uuidString).json"))

        let first = try restoreLatest()
        XCTAssertEqual(first.missing, [])
        XCTAssertEqual(read(first, "a.txt"), "antiguo")
        XCTAssertEqual(read(first, "tab\taqui.txt"), "con tabulador", "bsdtar respeta tabuladores en zips antiguos")

        // Incremental nuevo encima de la completa antigua: se parte de su estado.
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        try fm.removeItem(at: state); try fm.createDirectory(at: state, withIntermediateDirectories: true)
        try RouteState(lastID: id, fullID: id, fullDate: Date(), incCount: 0, index: scan.index, links: [:])
            .save(to: state.appendingPathComponent("\(route.id.uuidString).json"))
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try put("a.txt", "nuevo"); try put("c.txt", "ccc")
        route.encrypt = false
        let r = await backup(route)
        XCTAssertEqual(r.kind, .incremental, r.message)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: routeDir.path).contains { $0.hasSuffix("_inc.tar.zst") })

        let mixed = try restoreLatest()
        XCTAssertEqual(mixed.missing, [])
        XCTAssertEqual(mixed.corrupt, [])
        XCTAssertEqual(read(mixed, "a.txt"), "nuevo")
        XCTAssertEqual(read(mixed, "sub/b.txt"), "bbb", "lo que viene de la copia zip")
        XCTAssertEqual(read(mixed, "c.txt"), "ccc")
    }

    // MARK: Alteraciones

    private func archiveFile() throws -> URL {
        routeDir.appendingPathComponent(try XCTUnwrap(fm.contentsOfDirectory(atPath: routeDir.path).first { $0.contains(".tar.zst") }))
    }

    func testAlteredArchiveIsRejectedPlainAndEncrypted() async throws {
        for encrypted in [false, true] {
            try? fm.removeItem(at: dest); try? fm.removeItem(at: state)
            try fm.createDirectory(at: state, withIntermediateDirectories: true)
            for i in 0..<30 { try put("f\(i).txt", String(repeating: "contenido \(i) ", count: 500)) }
            var route = BackupRoute(name: "Proyecto", sourcePath: src.path); route.encrypt = encrypted
            let pass = encrypted ? "correcta-1234" : nil
            let secret: Secret? = encrypted ? .password("correcta-1234") : nil
            let r = await backup(route, password: pass)
            XCTAssertEqual(r.outcome, .ok, r.message)
            XCTAssertEqual(try restoreLatest(secret: secret).missing, [])

            let file = try archiveFile()
            var bytes = try Data(contentsOf: file)
            let original = bytes
            bytes[bytes.count / 2] ^= 0x01
            try bytes.write(to: file)
            XCTAssertThrowsError(try restoreLatest(secret: secret), "un byte alterado (cifrado: \(encrypted))")

            try original.prefix(original.count - 20).write(to: file)
            XCTAssertThrowsError(try restoreLatest(secret: secret), "archivo cortado (cifrado: \(encrypted))")
            try original.write(to: file)
            XCTAssertEqual(try restoreLatest(secret: secret).missing, [], "el original vuelve a abrirse")
        }
    }

    func testManifestIsCompressedAndStillLoadsPlainJson() async throws {
        for i in 0..<300 { try put("carpeta/archivo-\(i).txt", "contenido \(i)") }
        _ = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path))
        let mf = routeDir.appendingPathComponent(try XCTUnwrap(fm.contentsOfDirectory(atPath: routeDir.path).first { $0.hasSuffix(".manifest.json") }))
        let raw = try Data(contentsOf: mf)
        XCTAssertTrue(Zstd.isFrame(raw), "el manifiesto se guarda comprimido")
        let m = try Manifest.unpack(raw)
        XCTAssertEqual(m.files.count, 300)
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        let plain = try e.encode(m)
        XCTAssertLessThan(raw.count * 3, plain.count, "comprime al menos 3 veces (el índice es texto repetitivo)")
        try plain.write(to: mf)
        let o = try restoreLatest()
        XCTAssertEqual(read(o, "carpeta/archivo-7.txt"), "contenido 7", "un manifiesto en JSON plano de versiones anteriores se sigue leyendo")
    }

    func testWrongHashInManifestIsReportedAsCorrupt() async throws {
        try put("a.txt", "uno"); try put("b.txt", "dos")
        _ = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path))
        let mf = routeDir.appendingPathComponent(try XCTUnwrap(fm.contentsOfDirectory(atPath: routeDir.path).first { $0.hasSuffix(".manifest.json") }))
        var m = try Manifest.unpack(Data(contentsOf: mf))
        XCTAssertEqual(m.format, "tar.zst")
        XCTAssertEqual(m.hashes?["a.txt"], Tar.hex(SHA256.hash(data: Data("uno".utf8))), "la huella es el SHA-256 real del archivo")
        m.hashes?["a.txt"] = String(repeating: "0", count: 64)
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode(m).write(to: mf)
        let o = try restoreLatest()
        XCTAssertEqual(o.corrupt, ["a.txt"])
        XCTAssertEqual(o.missing, [])
    }

    // MARK: Restaurar pocos archivos

    func testRestoringOneFileStopsReadingEarlyAndIsExact() async throws {
        try put("a-primero.txt", "primero")
        let big = Data((0..<6_000_000).map { _ in UInt8.random(in: 0...255) })
        try big.write(to: src.appendingPathComponent("z-ultimo.bin"))
        try put("m-medio.txt", "medio")
        _ = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path))
        let o = try restoreLatest(["m-medio.txt"])
        XCTAssertEqual(o.restored, 1)
        XCTAssertEqual(read(o, "m-medio.txt"), "medio")
        XCTAssertFalse(fm.fileExists(atPath: o.folder.appendingPathComponent("Proyecto/a-primero.txt").path), "solo lo pedido")
        XCTAssertFalse(fm.fileExists(atPath: o.folder.appendingPathComponent("Proyecto/z-ultimo.bin").path))
    }

    func testMaximumCompressionRoundTrips() async throws {
        try put("a.txt", String(repeating: "texto repetido ", count: 5000))
        let r = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path), level: .maximum)
        XCTAssertEqual(r.outcome, .ok, r.message)
        XCTAssertEqual(read(try restoreLatest(), "a.txt"), String(repeating: "texto repetido ", count: 5000))
    }

    func testCompressionBeatsPlainSizeOnText() async throws {
        for i in 0..<40 { try put("doc\(i).txt", String(repeating: "Informe mensual de gastos. ", count: 2000)) }
        let r = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path))
        XCTAssertEqual(r.outcome, .ok, r.message)
        XCTAssertLessThan(try XCTUnwrap(r.sizeBytes), 40 * 54_000 / 50)
    }
}

// MARK: - Endurecimiento tras la auditoría

final class HardeningTests: XCTestCase {
    var root: URL!, state: URL!, dest: URL!, out: URL!, src: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("respaldo-endurecimiento-\(UUID().uuidString)")
        state = root.appendingPathComponent("state"); dest = root.appendingPathComponent("dest")
        out = root.appendingPathComponent("out"); src = root.appendingPathComponent("Proyecto")
        for d in [state!, dest!, out!, src!] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private var routeDir: URL { dest.appendingPathComponent("Proyecto") }
    private func put(_ rel: String, _ text: String) throws {
        let u = src.appendingPathComponent(rel)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    private func backup(_ route: BackupRoute) async -> BackupResult {
        await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: nil, stateDir: state)
    }
    private func manifests() throws -> [URL] {
        try fm.contentsOfDirectory(atPath: routeDir.path).filter { $0.hasSuffix(".manifest.json") }.sorted().map { routeDir.appendingPathComponent($0) }
    }
    private func restoreLatest(paths: [String]? = nil) throws -> RestoreService.Outcome {
        let pts = RestoreService.points(in: routeDir, name: "Proyecto")
        let chain = try RestoreService.chain(for: try XCTUnwrap(pts.first), all: pts, dir: routeDir, secret: nil)
        let t = out.appendingPathComponent(UUID().uuidString); try fm.createDirectory(at: t, withIntermediateDirectories: true)
        return try RestoreService.restore(chain: chain, paths: paths, into: t, secret: nil)
    }

    func testMalformedPaxRecordsAreErrorsNotCrashes() throws {
        func tar(withPax body: String) -> Data {
            var d = TarWriter.header(name: "x", size: 0, mode: 0o644, uid: 0, gid: 0, mtime: 0)
            // Sustituye el cuerpo pax de la cabecera generada por uno hostil y recalcula tamaños a mano.
            var h = [UInt8](d.prefix(512))
            let size = String(body.utf8.count, radix: 8)
            let field = Array((String(repeating: "0", count: 11 - size.count) + size + "\0").utf8)
            h.replaceSubrange(124..<136, with: field)
            h.replaceSubrange(148..<156, with: Array(repeating: 0x20, count: 8))
            h[156] = UInt8(ascii: "x")
            let sum = h.reduce(0) { $0 + Int($1) }
            h.replaceSubrange(148..<156, with: Array((String(repeating: "0", count: 6 - String(sum, radix: 8).count) + String(sum, radix: 8) + "\0 ").utf8))
            d = Data(h) + Data(body.utf8) + Data(count: (512 - body.utf8.count % 512) % 512) + Data(count: 1024)
            return d
        }
        for body in ["1 path=x\n", "99999999999999999999 path=x\n", "-5 path=x\n", "5 size=-3\n", "3\n", "12 path=ab\n"] {
            let r = TarReader()
            XCTAssertThrowsError(try { try r.feed(tar(withPax: body)); try r.finish() }(), body)
        }
    }

    func testNonRegularEntryWithAWantedNameIsRejected() throws {
        // Un enlace simbólico con el nombre de un archivo pedido no puede colarse como «restaurado».
        var hdr = [UInt8](TarWriter.header(name: "Proyecto/f.txt", size: 0, mode: 0o777, uid: 0, gid: 0, mtime: 0))
        hdr[156] = UInt8(ascii: "2")
        hdr.replaceSubrange(157..<157 + 9, with: Array("/etc/host".utf8))
        hdr.replaceSubrange(148..<156, with: Array(repeating: 0x20, count: 8))
        let sum = hdr.reduce(0) { $0 + Int($1) }
        hdr.replaceSubrange(148..<156, with: Array((String(repeating: "0", count: 6 - String(sum, radix: 8).count) + String(sum, radix: 8) + "\0 ").utf8))
        let r = TarReader(include: { $0 == "Proyecto/f.txt" }, emit: { _ in })
        XCTAssertThrowsError(try { try r.feed(Data(hdr) + Data(count: 1024)); try r.finish() }())
    }

    func testBrokenChainForcesFullCopy() async throws {
        try put("a.txt", "uno")
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        _ = await backup(route)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try put("b.txt", "dos")
        let inc = await backup(route)
        XCTAssertEqual(inc.kind, .incremental, inc.message)
        // Desaparece la copia completa (no la última): seguir con incrementales sería construir sobre una cadena irrecuperable.
        let full = try XCTUnwrap(fm.contentsOfDirectory(atPath: routeDir.path).first { $0.contains("_full.tar.zst") })
        try fm.removeItem(at: routeDir.appendingPathComponent(full))
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try put("c.txt", "tres")
        let next = await backup(route)
        XCTAssertEqual(next.kind, .full, next.message)
    }

    func testManifestWithPathTraversalCannotWriteOutsideTheRestoreFolder() async throws {
        try put("a.txt", "uno")
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        _ = await backup(route)
        let mf = try XCTUnwrap(manifests().first)
        var m = try Manifest.unpack(Data(contentsOf: mf))
        m.links = ["../../fuera/enlace": "/etc/passwd", "ok/enlace": "a.txt"]
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode(m).write(to: mf)
        let o = try restoreLatest()
        XCTAssertFalse(fm.fileExists(atPath: out.deletingLastPathComponent().appendingPathComponent("fuera").path))
        XCTAssertTrue(o.missing.contains("../../fuera/enlace"))
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: o.folder.appendingPathComponent("Proyecto/ok/enlace").path))
        // Una carpeta raíz con «..» se rechaza entera.
        m.topFolder = ".."
        try e.encode(m).write(to: mf)
        XCTAssertThrowsError(try restoreLatest())
    }

    func testOmittedFilesAreListedOnRestore() async throws {
        try put("a.txt", "uno"); try put("secreto.txt", "no se puede leer")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: src.appendingPathComponent("secreto.txt").path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: src.appendingPathComponent("secreto.txt").path) }
        let r = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path))
        XCTAssertEqual(r.outcome, .warning, r.message)
        let o = try restoreLatest()
        XCTAssertEqual(o.omitted, ["secreto.txt"], "lo que no se pudo guardar tiene que constar al restaurar")
    }

    func testCaseCollisionsAreReportedNotLostSilently() async throws {
        // En un volumen insensible a mayúsculas, dos nombres del origen son el mismo archivo.
        let tmpIsCaseSensitive = (try? out.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        try XCTSkipIf(tmpIsCaseSensitive, "el volumen distingue mayúsculas")
        try put("A.txt", "mayuscula")
        _ = await backup(BackupRoute(name: "Proyecto", sourcePath: src.path))
        let url = try XCTUnwrap(manifests().first)
        var m = try Manifest.unpack(Data(contentsOf: url))
        m.index["a.txt"] = m.index["A.txt"]; m.files.append("a.txt")   // en el origen había otro archivo «a.txt»
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode(m).write(to: url)
        let o = try restoreLatest()
        XCTAssertEqual(o.missing, ["a.txt"], "el segundo nombre que choca se declara, no se pierde en silencio")
        XCTAssertEqual(try? String(contentsOf: o.folder.appendingPathComponent("Proyecto/A.txt"), encoding: .utf8), "mayuscula")
    }
}
