import XCTest
@testable import Respaldo

/// Un disco de verdad no se parece a una carpeta de ejemplo: enlaces (también rotos y en bucle), archivos vacíos, ya
/// comprimidos, sin permiso, con nombres raros, de más de 4 GB… Cada caso pasa por el motor real, con y sin cifrado, en
/// copia completa e incremental, y después se restaura y se compara byte a byte.
/// Regla que se comprueba: nada puede faltar en la restauración sin figurar como omitido en el aviso.
final class HostileTreeTests: XCTestCase {
    var root: URL!, state: URL!, dest: URL!, out: URL!, src: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("respaldo-hostil-\(UUID().uuidString)")
        state = root.appendingPathComponent("state"); dest = root.appendingPathComponent("dest")
        out = root.appendingPathComponent("out"); src = root.appendingPathComponent("Proyecto")
        for d in [state!, dest!, out!, src!] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws {
        // Los archivos sin permiso impedirían borrar la carpeta temporal.
        for f in (fm.enumerator(atPath: root.path)?.allObjects as? [String]) ?? [] {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(f).path)
        }
        try? fm.removeItem(at: root)
    }

    private func put(_ rel: String, _ data: Data) throws {
        let u = src.appendingPathComponent(rel)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: u)
    }

    private func random(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }

    /// Rutas relativas de archivos normales legibles (lo que obligatoriamente tiene que volver).
    private func buildTree(withUnreadable: Bool) throws -> (mustRestore: [String: Data], mayBeMissing: Set<String>) {
        var must: [String: Data] = [:]
        var missingOK: Set<String> = []
        func file(_ rel: String, _ d: Data) throws { try put(rel, d); must[rel] = d }

        try file("notas.txt", Data("hola".utf8))
        try file("vacio.txt", Data())
        try file("src/profundo/a/b/c/d/e/f/g/h.txt", Data("hondo".utf8))
        try file(".env", Data("SECRETO=1".utf8))
        // Ya comprimidos: zip -n los quería guardar sin comprimir, que por tubería no se puede.
        for ext in ["png", "jpg", "zip", "mp4", "mov", "pptx", "docx", "gz", "dmg", "heic"] { try file("comprimidos/x.\(ext)", random(40_000)) }
        // Nombres difíciles.
        for name in ["a[1].txt", "ñandú *?.txt", "con espacios  dobles.txt", "-guion.txt", "emoji 😀.txt", "tab\taqui.txt",
                     "comilla'simple.txt", "comilla\"doble.txt", "\\barra.txt", "#almohadilla.txt", "~tilde.txt", "e\u{301}.txt", "é.txt",
                     "punto.", "  espacios al inicio.txt", "salto\nde linea.txt", String(repeating: "n", count: 200) + ".txt"] {
            try file("nombres/" + name, Data(name.utf8))
        }
        // Binario grande y repetitivo.
        try file("grande/aleatorio.bin", random(30_000_000))
        try file("grande/ceros.bin", Data(count: 20_000_000))

        // Enlaces: a archivo, a carpeta, relativo, absoluto, roto y en bucle.
        let s = src.path
        try fm.createSymbolicLink(atPath: s + "/enlaces_a_archivo", withDestinationPath: "notas.txt")
        try fm.createDirectory(atPath: s + "/enlaces", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: s + "/enlaces/a_carpeta", withDestinationPath: "../src")
        try fm.createSymbolicLink(atPath: s + "/enlaces/absoluto", withDestinationPath: s + "/notas.txt")
        try fm.createSymbolicLink(atPath: s + "/enlaces/roto", withDestinationPath: "no-existe")
        try fm.createSymbolicLink(atPath: s + "/enlaces/bucle_a", withDestinationPath: "bucle_b")
        try fm.createSymbolicLink(atPath: s + "/enlaces/bucle_b", withDestinationPath: "bucle_a")
        try fm.createSymbolicLink(atPath: s + "/enlaces/roto_a_carpeta", withDestinationPath: "/no/existe/carpeta")
        // Enlace duro y tubería con nombre (no se pueden ni deben copiar).
        try fm.linkItem(atPath: s + "/notas.txt", toPath: s + "/duro.txt"); must["duro.txt"] = Data("hola".utf8)
        XCTAssertEqual(mkfifo(s + "/tuberia", 0o644), 0)
        missingOK.insert("tuberia")

        if withUnreadable {
            try put("privado/secreto.txt", Data("sin permiso".utf8))
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: s + "/privado/secreto.txt")
            missingOK.insert("privado/secreto.txt")
        }
        return (must, missingOK)
    }

    private let recoveryKey = RecoveryKey.generate()   // como en la app: la misma en todas las copias

    private func backup(_ route: BackupRoute, password: String?) async -> BackupResult {
        var o = BackupEngine.Options(); o.force = true
        return await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: password,
                                      recoveryKey: password == nil ? nil : recoveryKey, stateDir: state, options: o)
    }

    private var routeDir: URL { dest.appendingPathComponent("Proyecto") }

    private func restoreLatest(secret: Secret?) throws -> URL {
        let pts = RestoreService.points(in: routeDir, name: "Proyecto")
        let p = try XCTUnwrap(pts.first, "no hay ningún punto de restauración")
        let chain = try RestoreService.chain(for: p, all: pts, dir: routeDir, secret: secret)
        let target = out.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let res = try RestoreService.restore(chain: chain, paths: nil, into: target, secret: secret)
        XCTAssertEqual(res.missing, [], "la restauración no puede perder nada sin decirlo")
        return res.folder
    }

    private func check(encrypted: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let (must, missingOK) = try buildTree(withUnreadable: true)
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        route.encrypt = encrypted
        let pass = encrypted ? "correcta-1234" : nil
        let secret: Secret? = encrypted ? .password("correcta-1234") : nil

        // Completa.
        let r1 = await backup(route, password: pass)
        XCTAssertTrue(r1.outcome == .ok || r1.outcome == .warning, "completa: \(r1.outcome) \(r1.message)", file: file, line: line)
        XCTAssertEqual(r1.kind, .full, file: file, line: line)
        // Lo que no se pudo copiar se dice, con su cifra.
        if r1.outcome == .warning { XCTAssertTrue(r1.message.contains("NO están en la copia"), r1.message, file: file, line: line) }
        XCTAssertEqual(r1.outcome, .warning, "hay archivos ilegibles y enlaces rotos: tiene que avisar", file: file, line: line)

        var folder = try restoreLatest(secret: secret)
        func verify(_ stage: String) {
            let base = folder.appendingPathComponent("Proyecto")
            for (rel, data) in must {
                XCTAssertEqual(try? Data(contentsOf: base.appendingPathComponent(rel)), data, "\(stage): falta o difiere \(rel)",
                               file: file, line: line)
            }
            // Los enlaces vuelven como enlaces, con el mismo destino, también los rotos y los que forman un bucle.
            for rel in ["enlaces_a_archivo", "enlaces/a_carpeta", "enlaces/absoluto", "enlaces/roto", "enlaces/bucle_a",
                        "enlaces/bucle_b", "enlaces/roto_a_carpeta"] {
                XCTAssertEqual(try? fm.destinationOfSymbolicLink(atPath: base.appendingPathComponent(rel).path),
                               try? fm.destinationOfSymbolicLink(atPath: src.appendingPathComponent(rel).path),
                               "\(stage): el enlace \(rel) no se restauró igual", file: file, line: line)
            }
            // Lo que no se puede copiar (roto, tubería, sin permiso) no aparece, y el aviso lo ha dicho.
            for rel in missingOK {
                XCTAssertNil(try? Data(contentsOf: base.appendingPathComponent(rel)), "\(stage): \(rel) no debería existir", file: file, line: line)
            }
        }
        verify("completa")

        // Incremental con un cambio, un archivo nuevo y uno borrado.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try put("notas.txt", Data("hola cambiado".utf8))
        try put("nuevo.txt", Data("nuevo".utf8))
        try fm.removeItem(at: src.appendingPathComponent(".env"))
        var must2 = must
        must2["notas.txt"] = Data("hola cambiado".utf8); must2["nuevo.txt"] = Data("nuevo".utf8); must2["duro.txt"] = Data("hola".utf8)
        must2[".env"] = nil
        let r2 = await backup(route, password: pass)
        XCTAssertTrue(r2.outcome == .ok || r2.outcome == .warning, "incremental: \(r2.outcome) \(r2.message)", file: file, line: line)
        XCTAssertEqual(r2.kind, .incremental, r2.message, file: file, line: line)
        folder = try restoreLatest(secret: secret)
        let base = folder.appendingPathComponent("Proyecto")
        XCTAssertEqual(try? Data(contentsOf: base.appendingPathComponent("notas.txt")), Data("hola cambiado".utf8), file: file, line: line)
        XCTAssertEqual(try? Data(contentsOf: base.appendingPathComponent("nuevo.txt")), Data("nuevo".utf8), file: file, line: line)
        XCTAssertEqual(try? Data(contentsOf: base.appendingPathComponent("grande/aleatorio.bin")), must["grande/aleatorio.bin"], file: file, line: line)
        XCTAssertFalse(fm.fileExists(atPath: base.appendingPathComponent(".env").path), "lo borrado no debe volver", file: file, line: line)
    }

    func testHostileTreeUnencrypted() async throws { try await check(encrypted: false) }

    /// El caso que falló en el mundo real: el zip sale por una tubería y ahí no se puede guardar sin comprimir.
    func testHostileTreeEncrypted() async throws { try await check(encrypted: true) }

    /// Un archivo de más de 4 GB necesita zip64; por tubería no se sabe el tamaño de antemano.
    func testFileOverFourGigabytesEncrypted() async throws {
        let big = src.appendingPathComponent("enorme.bin")
        fm.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: 4_500_000_000)       // dispersa: casi no ocupa disco
        try h.seek(toOffset: 4_400_000_000); try h.write(contentsOf: Data("final".utf8)); try h.close()
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path); route.encrypt = true
        let r = await backup(route, password: "correcta-1234")
        XCTAssertEqual(r.outcome, .ok, r.message)
        let folder = try restoreLatest(secret: .password("correcta-1234"))
        let size = (try fm.attributesOfItem(atPath: folder.appendingPathComponent("Proyecto/enorme.bin").path)[.size] as? Int) ?? 0
        XCTAssertEqual(size, 4_500_000_000)
    }
}
