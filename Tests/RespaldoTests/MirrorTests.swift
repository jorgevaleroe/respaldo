import XCTest
@testable import Respaldo

final class MirrorTests: XCTestCase {
    var root: URL!, primary: URL!, secondary: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-mtest-\(UUID().uuidString)")
        primary = root.appendingPathComponent("primary/Proyecto")
        secondary = root.appendingPathComponent("disco")
        for d in [primary!, secondary!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func put(_ name: String, _ text: String, in dir: URL? = nil) throws {
        try Data(text.utf8).write(to: (dir ?? primary).appendingPathComponent(name))
    }

    private var target: URL { secondary.appendingPathComponent("Proyecto") }

    func testCopiesWhatIsMissingAndIsIdempotent() throws {
        try put("Proyecto_2026-10-25_1900_full.zip", "zip-1")
        try put("Proyecto_2026-10-25_1900.manifest.json", "m-1")
        let first = Mirror.sync(routeDir: primary, to: secondary)
        XCTAssertNil(first.error)
        XCTAssertEqual(first.copied, 2)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Proyecto_2026-10-25_1900_full.zip"), encoding: .utf8), "zip-1")

        let again = Mirror.sync(routeDir: primary, to: secondary)
        XCTAssertEqual(again.copied, 0, "no repite lo que ya está")
    }

    func testCatchesUpAfterTheDiskWasAway() throws {
        try put("Proyecto_2026-10-25_1900_full.zip", "a"); try put("Proyecto_2026-10-25_1900.manifest.json", "ma")
        _ = Mirror.sync(routeDir: primary, to: secondary)
        // dos copias más mientras el disco no estaba
        try put("Proyecto_2026-10-26_1300_inc.zip", "b"); try put("Proyecto_2026-10-26_1300.manifest.json", "mb")
        try put("Proyecto_2026-10-27_1300_inc.zip", "c"); try put("Proyecto_2026-10-27_1300.manifest.json", "mc")
        let r = Mirror.sync(routeDir: primary, to: secondary)
        XCTAssertEqual(r.copied, 4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path).count, 6)
    }

    func testNeverOverwritesOrDeletes() throws {
        try put("Proyecto_2026-10-25_1900_full.zip", "original")
        // la réplica ya tiene un archivo con el mismo nombre pero contenido distinto
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try put("Proyecto_2026-10-25_1900_full.zip", "DISTINTO Y MÁS LARGO", in: target)
        // y un archivo propio que no existe en el principal
        try put("suyo.txt", "no lo toques", in: target)

        let r = Mirror.sync(routeDir: primary, to: secondary)
        XCTAssertEqual(r.conflicts, 1)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Proyecto_2026-10-25_1900_full.zip"), encoding: .utf8), "DISTINTO Y MÁS LARGO")
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("suyo.txt"), encoding: .utf8), "no lo toques")
    }

    func testIgnoresHiddenPartialFiles() throws {
        try put(".Proyecto_2026-10-25_1900_full.zip.partial", "a medias")
        try put("Proyecto_2026-10-25_1800_full.zip", "bien")
        let r = Mirror.sync(routeDir: primary, to: secondary)
        XCTAssertEqual(r.copied, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(".Proyecto_2026-10-25_1900_full.zip.partial").path))
    }

    func testStopsWhenCancelled() throws {
        for i in 0..<5 { try put("Proyecto_2026-10-2\(i)_1900_full.zip", "x\(i)") }
        let c = RunControl(); c.cancel(.user)
        let r = Mirror.sync(routeDir: primary, to: secondary, control: c)
        XCTAssertEqual(r.copied, 0)
        XCTAssertNotNil(r.error)
    }
}

final class PlacementTests: XCTestCase {
    func testMoveInSameVolumeRenamesWithoutCopyingAndNeverOverwrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-ptest-\(UUID().uuidString)")
        let work = root.appendingPathComponent("work"), dest = root.appendingPathComponent("dest")
        for d in [work, dest] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }

        let f = work.appendingPathComponent("a.zip"); try Data("contenido".utf8).write(to: f)
        XCTAssertTrue(BackupEngine.sameVolume(f, dest))
        try BackupEngine.place(f, in: dest, move: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.path), "movido, no copiado")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("a.zip"), encoding: .utf8), "contenido")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dest.path), ["a.zip"], "sin restos .partial")

        let g = work.appendingPathComponent("a.zip"); try Data("otro".utf8).write(to: g)
        XCTAssertThrowsError(try BackupEngine.place(g, in: dest, move: true), "no pisa lo que ya existe")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("a.zip"), encoding: .utf8), "contenido")
    }

    func testCopyModeLeavesTheOriginalUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-ptest-\(UUID().uuidString)")
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        for d in [a, b] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let f = a.appendingPathComponent("x.zip"); try Data("datos".utf8).write(to: f)
        try BackupEngine.place(f, in: b)   // move: false (réplica): el original no se mueve ni siquiera en el mismo disco
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.appendingPathComponent("x.zip").path))
    }

    func testStreamEncryptorMatchesFileEncryptionAcrossChunkBoundaries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-stest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Tamaños justo en los bordes de bloque: el último bloque debe marcarse bien en todos.
        for size in [0, 1, Crypto.chunkSize - 1, Crypto.chunkSize, Crypto.chunkSize + 1, Crypto.chunkSize * 2, Crypto.chunkSize * 2 + 7] {
            let plain = Data((0..<size).map { _ in UInt8.random(in: 0...255) })
            let enc = root.appendingPathComponent("e\(size)"), out = root.appendingPathComponent("o\(size)")
            let e = try Crypto.StreamEncryptor(output: enc, password: "correcta-1234")
            var i = 0
            while i < plain.count { let n = min(65_536, plain.count - i); try e.write(plain.subdata(in: i..<i + n)); i += n }
            try e.finish()
            try Crypto.decrypt(input: enc, output: out, password: "correcta-1234")
            XCTAssertEqual(try Data(contentsOf: out), plain, "tamaño \(size)")
        }
    }
}
