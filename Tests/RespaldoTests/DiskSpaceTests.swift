import XCTest
@testable import Respaldo

/// Que una copia nunca deje el Mac sin espacio (24 nov 2026: una completa de Trabajo llenó el disco hasta 9 GB libres).
final class DiskSpaceTests: XCTestCase {
    var root: URL!
    var state: URL!
    var dest: URL!
    var mountPoint: URL?

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-test-\(UUID().uuidString)")
        state = root.appendingPathComponent("state")
        dest = root.appendingPathComponent("dest")
        for d in [root!, state!, dest!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws {
        if let mountPoint { _ = shell("/usr/bin/hdiutil", ["detach", "-force", mountPoint.path]) }
        try? FileManager.default.removeItem(at: root)
    }

    /// Lleva la cuenta de las consultas de espacio y responde lo que diga `answer`.
    final class FakeDisk: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [URL] = []
        let answer: (Int) -> Int64
        init(_ answer: @escaping (Int) -> Int64) { self.answer = answer }
        var calls: [URL] { lock.withLock { _calls } }
        func free(_ url: URL) -> Int64? {
            let n = lock.withLock { _calls.append(url); return _calls.count }
            return answer(n)
        }
    }

    private func options(_ disk: FakeDisk? = nil, reserve: Int64 = 1 << 20) -> BackupEngine.Options {
        var o = BackupEngine.Options()
        o.force = true
        o.incremental = false
        o.systemReserve = reserve
        o.otherReserve = reserve
        o.spaceCheckEvery = 1
        if let disk { o.freeSpace = { disk.free($0) } }
        return o
    }

    private func makeSource(files: Int = 6, bytes: Int = 2 << 20, compressible: Bool = false) throws -> URL {
        let src = root.appendingPathComponent("Proyecto")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let line = Data("una línea de texto que se repite y comprime muy bien\n".utf8)
        for i in 0..<files {
            let data = compressible
                ? Data((0..<(bytes / line.count + 1)).flatMap { _ in line }.prefix(bytes))
                : Data((0..<bytes).map { _ in UInt8.random(in: 0...255) })
            try data.write(to: src.appendingPathComponent("archivo-\(i).bin"))
        }
        return src
    }

    private func routeFiles(_ base: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (base ?? dest).appendingPathComponent("Proyecto").path)) ?? []).sorted()
    }

    /// Carpetas de trabajo `respaldo-*` del motor que siguen en el temporal (las de las pruebas no cuentan).
    private func engineTempDirs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
            .filter { $0.hasPrefix("respaldo-") && !$0.hasPrefix("respaldo-test-") }
    }

    @discardableResult
    private func shell(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    // MARK: Antes de empezar

    func testDoesNotStartIfItWouldEatTheReserve() async throws {
        let src = try makeSource()
        let disk = FakeDisk { _ in 200 << 20 }   // 200 MB libres, y se reservan 15 GB
        var o = options(disk)
        o.systemReserve = 15 << 30
        let tempBefore = engineTempDirs()
        let r = await BackupEngine.run(route: BackupRoute(name: "Proyecto", sourcePath: src.path), source: src,
                                       destinationRoot: dest, password: nil, stateDir: state, options: o)
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertTrue(r.message.contains("Falta espacio en el disco del Mac"), r.message)
        XCTAssertTrue(r.message.contains("se dejan"), r.message)
        XCTAssertEqual(routeFiles(), [], "no se escribe nada en el destino")
        XCTAssertEqual(engineTempDirs(), tempBefore, "ni queda nada en el temporal")
    }

    // MARK: A mitad de camino

    func testStopsMidwayWhenTheDiskFillsUpAndLeavesNothingBehind() async throws {
        let src = try makeSource()
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        // Al empezar hay sitio de sobra; en cuanto empieza a comprimir, otra cosa llena el disco.
        let disk = FakeDisk { n in n == 1 ? 1 << 40 : 0 }
        let tempBefore = engineTempDirs()
        let r = await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: nil,
                                       stateDir: state, options: options(disk))
        XCTAssertEqual(r.outcome, .failed, "cuenta como fallo: se reintenta en una hora, no en bucle")
        XCTAssertTrue(r.message.contains("Copia detenida para no llenar el disco del Mac"), r.message)
        XCTAssertGreaterThan(disk.calls.count, 1, "se vigiló el espacio durante la compresión")
        XCTAssertEqual(routeFiles(), [])
        XCTAssertEqual(engineTempDirs(), tempBefore, "la copia a medias se borró")

        // No ha dejado estado a medias: con sitio, la siguiente es una completa normal.
        let again = await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: nil,
                                           stateDir: state, options: options())
        XCTAssertEqual(again.outcome, .ok, again.message)
        XCTAssertEqual(again.kind, .full)
    }

    func testUserCancelIsStillACancelNotALowSpaceFailure() async throws {
        let src = try makeSource()
        let control = RunControl()
        control.cancel(.user)
        let r = await BackupEngine.run(route: BackupRoute(name: "Proyecto", sourcePath: src.path), source: src,
                                       destinationRoot: dest, password: nil, stateDir: state, options: options(), control: control)
        XCTAssertEqual(r.outcome, .cancelled)
    }

    // MARK: Cálculo del espacio necesario

    func testEstimateUsesTheRealCompressionRatio() {
        let gb: Int64 = 1 << 30
        // Sin datos: el tamaño sin comprimir (lo de antes).
        XCTAssertEqual(BackupEngine.estimatedArchiveSize(bytes: 74 * gb, ratio: nil, lastFullSize: nil), Int64(Double(74 * gb) * 1.05))
        // Con la proporción de la última completa (Trabajo: 22 GB de 74): ~28 GB en vez de 78.
        let est = BackupEngine.estimatedArchiveSize(bytes: 74 * gb, ratio: 22.0 / 74.0, lastFullSize: nil)
        XCTAssertEqual(Double(est) / Double(gb), 27.5, accuracy: 0.1)
        // Sin proporción pero con una completa en el destino: esa más un 30 %.
        XCTAssertEqual(BackupEngine.estimatedArchiveSize(bytes: 74 * gb, ratio: nil, lastFullSize: 22 * gb), Int64(Double(22 * gb) * 1.3))
        // Nunca más que sin comprimir, ni una proporción absurda por debajo del 5 %.
        XCTAssertEqual(BackupEngine.estimatedArchiveSize(bytes: 10 * gb, ratio: 3, lastFullSize: nil), Int64(Double(10 * gb) * 1.05))
        XCTAssertEqual(BackupEngine.estimatedArchiveSize(bytes: 100 * gb, ratio: 0.0001, lastFullSize: nil), Int64(Double(100 * gb) * 0.05 * 1.25))
    }

    func testTightDiskIsEnoughOnceTheCompressionRatioIsKnown() async throws {
        let src = try makeSource(files: 4, bytes: 5 << 20, compressible: true)   // 20 MB que comprimen casi del todo
        let route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        let first = await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: nil,
                                           stateDir: state, options: options())
        XCTAssertEqual(first.outcome, .ok, first.message)

        // Sitio para la copia comprimida, no para 20 MB sin comprimir: 1 MB de reserva + 256 MB de margen + 8 MB.
        let tight = FakeDisk { _ in (1 << 20) + (256 << 20) + (8 << 20) }
        let second = await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: nil,
                                            stateDir: state, options: options(tight))
        XCTAssertEqual(second.outcome, .ok, "con la proporción guardada cabe: \(second.message)")

        // Sin estado (se perdió), pero con la completa anterior en el destino: también cabe.
        let freshState = root.appendingPathComponent("state2")
        try FileManager.default.createDirectory(at: freshState, withIntermediateDirectories: true)
        let third = await BackupEngine.run(route: route, source: src, destinationRoot: dest, password: nil,
                                           stateDir: freshState, options: options(tight))
        XCTAssertEqual(third.outcome, .ok, "con la última completa del destino cabe: \(third.message)")

        // Sin ningún dato, se exige el tamaño sin comprimir y no cabe.
        let otherDest = root.appendingPathComponent("dest2")
        let otherState = root.appendingPathComponent("state3")
        for d in [otherDest, otherState] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let fourth = await BackupEngine.run(route: route, source: src, destinationRoot: otherDest, password: nil,
                                            stateDir: otherState, options: options(tight))
        XCTAssertEqual(fourth.outcome, .failed)
        XCTAssertTrue(fourth.message.contains("Falta espacio"), fourth.message)
    }

    // MARK: Destino en otro disco

    /// Con el destino en otro disco, la copia se escribe allí directamente: el disco del Mac no aloja la copia entera.
    func testExternalDestinationIsWrittenInPlaceAndVerified() async throws {
        let dmg = root.appendingPathComponent("externo.dmg")
        let mount = root.appendingPathComponent("Externo")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard shell("/usr/bin/hdiutil", ["create", "-size", "64m", "-fs", "APFS", "-volname", "RespaldoPrueba", dmg.path]) == 0,
              shell("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", mount.path, dmg.path]) == 0 else {
            throw XCTSkip("no se pudo montar una imagen de disco en este entorno")
        }
        mountPoint = mount
        XCTAssertFalse(BackupEngine.sameVolume(FileManager.default.temporaryDirectory, mount))
        XCTAssertFalse(BackupEngine.onSystemDisk(mount))

        let src = try makeSource(files: 3, bytes: 1 << 20)
        var route = BackupRoute(name: "Proyecto", sourcePath: src.path)
        route.encrypt = true
        let disk = FakeDisk { _ in 1 << 40 }
        let tempBefore = engineTempDirs()
        let r = await BackupEngine.run(route: route, source: src, destinationRoot: mount, password: "correcta-1234",
                                       stateDir: state, options: options(disk))
        XCTAssertEqual(r.outcome, .ok, r.message)
        XCTAssertEqual(engineTempDirs(), tempBefore)

        // Lo que se vigiló mientras se comprimía fue el disco externo, que es donde se estaba escribiendo.
        let watched = disk.calls.dropFirst(2)   // las dos primeras: destino y temporal, antes de empezar
        XCTAssertFalse(watched.isEmpty)
        XCTAssertTrue(watched.allSatisfy { $0.path.hasPrefix(mount.path) }, "\(watched.map(\.path))")

        let files = routeFiles(mount)
        XCTAssertEqual(files.filter { $0.hasSuffix("_full.tar.zst.enc") }.count, 1, "\(files)")
        XCTAssertEqual(files.filter { $0.hasSuffix(".manifest.json.enc") }.count, 1, "\(files)")
        XCTAssertFalse(files.contains { $0.hasSuffix(".partial") }, "no queda ningún provisional: \(files)")

        // Y se puede abrir: contiene los tres archivos.
        let archive = mount.appendingPathComponent("Proyecto").appendingPathComponent(files.first { $0.hasSuffix("_full.tar.zst.enc") }!)
        var names: [String] = []
        let reader = TarReader(onEntry: { if $0.type == UInt8(ascii: "0") { names.append($0.name) } })
        try ArchiveIO.decodeTar(file: archive, secret: .password("correcta-1234"), into: reader)
        XCTAssertEqual(names.sorted(), (0..<3).map { "Proyecto/archivo-\($0).bin" })
    }

    func testFailedExternalCopyLeavesNoPartialInTheDestination() async throws {
        let dmg = root.appendingPathComponent("externo.dmg")
        let mount = root.appendingPathComponent("Externo")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard shell("/usr/bin/hdiutil", ["create", "-size", "64m", "-fs", "APFS", "-volname", "RespaldoPrueba", dmg.path]) == 0,
              shell("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", mount.path, dmg.path]) == 0 else {
            throw XCTSkip("no se pudo montar una imagen de disco en este entorno")
        }
        mountPoint = mount
        let src = try makeSource(files: 3, bytes: 1 << 20)
        let disk = FakeDisk { n in n <= 2 ? 1 << 40 : 0 }   // se llena en cuanto empieza a escribir
        let r = await BackupEngine.run(route: BackupRoute(name: "Proyecto", sourcePath: src.path), source: src,
                                       destinationRoot: mount, password: nil, stateDir: state, options: options(disk))
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertTrue(r.message.contains("Copia detenida para no llenar el destino"), r.message)
        XCTAssertEqual(routeFiles(mount), [], "ni copia ni provisional")
    }

    // MARK: Restos

    func testOldPartialsOfThisRouteAreCleanedButNothingElse() async throws {
        let src = try makeSource(files: 1, bytes: 1000)
        let dir = dest.appendingPathComponent("Proyecto")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-3 * 86_400)
        func file(_ name: String, date: Date) throws -> URL {
            let u = dir.appendingPathComponent(name)
            try Data("x".utf8).write(to: u)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: u.path)
            return u
        }
        let stale = try file(".Proyecto_2020-01-01_0000_full.tar.zst.enc.partial", date: old)
        let fresh = try file(".Proyecto_2020-01-02_0000_full.tar.zst.enc.partial", date: Date())
        let otherRoute = try file(".Otra_2020-01-01_0000_full.tar.zst.partial", date: old)
        let userFile = try file("Proyecto_notas.partial", date: old)

        let r = await BackupEngine.run(route: BackupRoute(name: "Proyecto", sourcePath: src.path), source: src,
                                       destinationRoot: dest, password: nil, stateDir: state, options: options())
        XCTAssertEqual(r.outcome, .ok, r.message)
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: stale.path), "resto propio antiguo: fuera")
        XCTAssertTrue(fm.fileExists(atPath: fresh.path), "uno reciente puede estar escribiéndose: se queda")
        XCTAssertTrue(fm.fileExists(atPath: otherRoute.path), "de otra ruta: no se toca")
        XCTAssertTrue(fm.fileExists(atPath: userFile.path), "sin el punto inicial no es nuestro: no se toca")
    }
}
