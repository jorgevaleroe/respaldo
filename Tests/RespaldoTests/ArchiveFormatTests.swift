import XCTest
import CryptoKit
@testable import Respaldo

/// El formato de las copias (tar + zstd) se comprueba contra `bsdtar`, la herramienta del sistema con la que
/// se restaura: lo que escribimos tiene que abrirse en cualquier Mac, sin la app.
final class ArchiveFormatTests: XCTestCase {
    var root: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("respaldo-formato-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private let names = ["a.txt", "ñandú *?[x].txt", "tab\taqui.txt", "salto\nde linea.txt", "emoji 😀.txt", "-guion", "@arroba",
                         "dir/sub/profundo.txt", String(repeating: "carpeta-larga-", count: 12) + "/" + String(repeating: "ñ", count: 90) + ".txt", "vacio.txt", "e\u{301}.txt"]

    private func makeFiles() throws -> [String: Data] {
        var out: [String: Data] = [:]
        for (i, n) in names.enumerated() {
            let u = root.appendingPathComponent("src/" + n)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let d = n == "vacio.txt" ? Data() : Data((0..<(i * 777 + 5)).map { _ in UInt8.random(in: 0...255) })
            try d.write(to: u)
            out[n] = d
        }
        return out
    }

    private func writeTar(_ files: [String: Data], to tar: URL) throws -> [String: String] {
        var all = Data()
        let w = TarWriter { all.append($0) }
        var hashes: [String: String] = [:]
        for n in files.keys.sorted() {
            guard case .added(let h) = try w.add(path: root.appendingPathComponent("src/" + n).path, name: "Proyecto/" + n, control: RunControl()) else {
                XCTFail("no se añadió \(n)"); continue
            }
            hashes[n] = h
        }
        try w.finish()
        try all.write(to: tar)
        return hashes
    }

    private func run(_ args: [String]) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar"); p.arguments = args
        let o = Pipe(), e = Pipe(); p.standardOutput = o; p.standardError = e
        try p.run()
        let data = o.fileHandleForReading.readDataToEndOfFile()
        let err = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, String(decoding: err, as: UTF8.self))
        return String(decoding: data, as: UTF8.self)
    }

    func testBsdtarOpensWhatWeWrite() throws {
        let files = try makeFiles()
        let tar = root.appendingPathComponent("a.tar")
        _ = try writeTar(files, to: tar)
        let out = root.appendingPathComponent("out")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        _ = try run(["-xf", tar.path, "-C", out.path])
        for (n, d) in files { XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("Proyecto/" + n)), d, n) }
    }

    func testReaderSeesExactNamesAndHashes() throws {
        let files = try makeFiles()
        let tar = root.appendingPathComponent("a.tar")
        let hashes = try writeTar(files, to: tar)
        var seen: [String: String] = [:]
        let r = TarReader(wantHashes: true) { seen[$0.name] = $0.sha256 }
        let data = try Data(contentsOf: tar)
        for chunk in stride(from: 0, to: data.count, by: 1000) { try r.feed(data[chunk..<min(chunk + 1000, data.count)]) }
        try r.finish()
        XCTAssertEqual(Set(seen.keys), Set(files.keys.map { "Proyecto/" + $0 }))
        for (n, h) in hashes { XCTAssertEqual(seen["Proyecto/" + n], h, n) }
        for (n, d) in files { XCTAssertEqual(hashes[n], Tar.hex(SHA256.hash(data: d)), n) }
    }

    func testReaderReadsTarsMadeBybsdtar() throws {
        let files = try makeFiles()
        let tar = root.appendingPathComponent("b.tar")
        let list = root.appendingPathComponent("list0")
        try Data(files.keys.sorted().flatMap { Array(("src/" + $0).utf8) + [0] }).write(to: list)
        _ = try run(["-cf", tar.path, "-C", root.path, "--null", "-T", list.path, "--no-mac-metadata", "--no-xattrs"])
        var seen = Set<String>()
        let r = TarReader { seen.insert($0.name) }
        try r.feed(try Data(contentsOf: tar)); try r.finish()
        XCTAssertEqual(seen, Set(files.keys.map { "src/" + $0 }))
    }

    func testFilterKeepsOnlyChosenFilesAndStaysValidForBsdtar() throws {
        let files = try makeFiles()
        let tar = root.appendingPathComponent("a.tar")
        _ = try writeTar(files, to: tar)
        let chosen: Set<String> = ["Proyecto/ñandú *?[x].txt", "Proyecto/salto\nde linea.txt", "Proyecto/dir/sub/profundo.txt"]
        var filtered = Data()
        let r = TarReader(include: { chosen.contains($0) }, emit: { filtered.append($0) })
        try r.feed(try Data(contentsOf: tar)); try r.finish()
        let ftar = root.appendingPathComponent("f.tar")
        try filtered.write(to: ftar)
        let out = root.appendingPathComponent("out")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        _ = try run(["-xf", ftar.path, "-C", out.path])
        for n in names {
            let exists = fm.fileExists(atPath: out.appendingPathComponent("Proyecto/" + n).path)
            XCTAssertEqual(exists, chosen.contains("Proyecto/" + n), n)
        }
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("Proyecto/dir/sub/profundo.txt")), files["dir/sub/profundo.txt"])
    }

    func testHugeFileHeaderUsesPaxSize() throws {
        let h = TarWriter.header(name: "Proyecto/enorme.bin", size: 9_000_000_000, mode: 0o644, uid: 501, gid: 20, mtime: 1_700_000_000)
        var got: TarReader.Entry?
        let r = TarReader { got = $0 }
        try r.feed(h)
        // La cabecera anuncia 9 GB de datos: con enviar un trozo basta para ver que se interpretó el tamaño.
        try r.feed(Data(count: 1000))
        XCTAssertNil(got, "todavía faltan datos")
        let hdr = Data(h.suffix(512))
        XCTAssertEqual(String(decoding: hdr[0..<19], as: UTF8.self), "Proyecto/enorme.bin")
        XCTAssertTrue(String(decoding: h.prefix(1024), as: UTF8.self).contains("size=9000000000"))
    }

    func testCorruptHeaderAndTruncationAreErrors() throws {
        let files = try makeFiles()
        let tar = root.appendingPathComponent("a.tar")
        _ = try writeTar(files, to: tar)
        var data = try Data(contentsOf: tar)
        XCTAssertThrowsError(try { let r = TarReader(); try r.feed(data.prefix(data.count - 2048)); try r.finish() }())
        data[10] ^= 0xFF      // dentro del nombre de la primera cabecera
        XCTAssertThrowsError(try { let r = TarReader(); try r.feed(data); try r.finish() }())
    }

    func testChangedAndUnreadableFilesAreReported() throws {
        let f = root.appendingPathComponent("x.txt")
        try Data("hola".utf8).write(to: f)
        let w = TarWriter { _ in }
        XCTAssertEqual(try { if case .added = try w.add(path: f.path, name: "x", control: RunControl()) { return true } else { return false } }(), true)
        if case .unreadable = try w.add(path: root.appendingPathComponent("no-existe").path, name: "y", control: RunControl()) {} else { XCTFail() }
        let link = root.appendingPathComponent("enlace")
        try fm.createSymbolicLink(at: link, withDestinationURL: f)
        if case .unreadable = try w.add(path: link.path, name: "z", control: RunControl()) {} else { XCTFail("un enlace no se sigue") }
        let fifo = root.appendingPathComponent("fifo"); mkfifo(fifo.path, 0o644)
        if case .unreadable = try w.add(path: fifo.path, name: "t", control: RunControl()) {} else { XCTFail("una tubería no se lee") }
    }

    // MARK: zstd

    private func compress(_ data: Data, level: Int32 = 10, step: Int = 100_000) throws -> Data {
        var out = Data()
        let c = try Zstd.Compressor(level: level, workers: 2)
        for i in stride(from: 0, to: data.count, by: step) { try c.write(data[i..<min(i + step, data.count)]) { out.append($0) } }
        try c.finish { out.append($0) }
        return out
    }

    private func decompress(_ data: Data, step: Int = 7_777) throws -> Data {
        var out = Data()
        let d = try Zstd.Decompressor()
        for i in stride(from: 0, to: data.count, by: step) { try d.write(data[i..<min(i + step, data.count)]) { out.append($0) } }
        try d.finish()
        return out
    }

    func testZstdRoundTripAndLevels() throws {
        let text = Data(String(repeating: "Respaldo de Distribuciones Ribera. ", count: 40_000).utf8)
        let noise = Data((0..<500_000).map { _ in UInt8.random(in: 0...255) })
        for input in [text, noise, text + noise + text, Data()] {
            for level in [Int32(3), 10, 19] {
                let z = try compress(input, level: level)
                XCTAssertEqual(try decompress(z), input)
            }
        }
        XCTAssertLessThan(try compress(text).count, text.count / 50)
    }

    func testZstdDetectsDamageAndTruncation() throws {
        let input = Data(String(repeating: "contenido que se repite ", count: 20_000).utf8) + Data((0..<100_000).map { _ in UInt8.random(in: 0...255) })
        let z = try compress(input)
        XCTAssertThrowsError(try decompress(z.prefix(z.count - 10)), "cortado")
        XCTAssertThrowsError(try decompress(Data()), "vacío")
        var bad = z; bad[z.count / 2] ^= 0x01
        XCTAssertThrowsError(try decompress(bad), "un byte alterado")
        var tail = z; tail[tail.count - 1] ^= 0x01
        XCTAssertThrowsError(try decompress(tail), "suma de control alterada")
    }

    func testTarZstdOpensWithTheSystemTools() throws {
        let files = try makeFiles()
        let tar = root.appendingPathComponent("a.tar")
        _ = try writeTar(files, to: tar)
        let z = try compress(try Data(contentsOf: tar))
        // El sistema no trae zstd: lo que se comprueba es que la salida es un marco zstd estándar (magic) que nuestro
        // descompresor devuelve idéntico; zstd de Homebrew, si existe, lo confirma.
        XCTAssertEqual(Array(z.prefix(4)), [0x28, 0xB5, 0x2F, 0xFD])
        XCTAssertEqual(try decompress(z), try Data(contentsOf: tar))
        if fm.isExecutableFile(atPath: "/opt/homebrew/bin/zstd") {
            let f = root.appendingPathComponent("a.tar.zst"); try z.write(to: f)
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/zstd"); p.arguments = ["-tq", f.path]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
    }
}
