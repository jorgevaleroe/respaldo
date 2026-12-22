import XCTest
@testable import Respaldo

/// Quitar la copia local de lo que iCloud ya tiene: solo copias, solo subidas del todo, y nunca borrar nada.
final class CloudEvictionTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func file(_ name: String, bytes: Int = 1000) throws {
        try Data(repeating: 7, count: bytes).write(to: dir.appendingPathComponent(name))
    }

    private let ready = CloudEviction.Status(ubiquitous: true, uploaded: true, uploading: false, hasLocalCopy: true, conflicts: false)

    func testOnlyUploadedArchivesAreEvicted() throws {
        try file("Trabajo_2026-11-24_1815_full.tar.zst.enc", bytes: 5000)
        try file("Trabajo_2026-11-25_1500_inc.tar.zst", bytes: 300)
        try file("Trabajo_2026-11-24_1815.manifest.json.enc")              // manifiesto: se queda en local
        try file(".Trabajo_2026-11-26_1500_full.tar.zst.enc.partial")      // provisional: nunca
        try file("Trabajo_2026-11-26_1500_inc.tar.zst.enc")               // aún subiendo
        try file("Trabajo_2026-11-27_1500_inc.tar.zst.enc")               // ya sin copia local
        try file("Trabajo_2026-11-28_1500_inc.tar.zst.enc")               // conflicto en iCloud

        var evicted: [String] = []
        let report = CloudEviction.evictUploaded(in: dir, status: { url in
            var s = self.ready
            switch url.lastPathComponent {
            case "Trabajo_2026-11-26_1500_inc.tar.zst.enc": s.uploaded = false; s.uploading = true
            case "Trabajo_2026-11-27_1500_inc.tar.zst.enc": s.hasLocalCopy = false
            case "Trabajo_2026-11-28_1500_inc.tar.zst.enc": s.conflicts = true
            default: break
            }
            return s
        }, evict: { evicted.append($0.lastPathComponent) })

        XCTAssertEqual(evicted, ["Trabajo_2026-11-24_1815_full.tar.zst.enc", "Trabajo_2026-11-25_1500_inc.tar.zst"])
        XCTAssertEqual(report, CloudEviction.Report(evicted: 2, bytes: 5300))
        // No borra nada: todos los archivos siguen ahí.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 7)
    }

    func testNothingHappensOutsideICloud() throws {
        try file("Trabajo_2026-11-24_1815_full.tar.zst")
        var calls = 0
        // Estado real del sistema: una carpeta temporal no está en iCloud.
        let report = CloudEviction.evictUploaded(in: dir, evict: { _ in calls += 1 })
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(report, CloudEviction.Report())
        XCTAssertEqual(CloudEviction.status(dir.appendingPathComponent("Trabajo_2026-11-24_1815_full.tar.zst"))?.ubiquitous, false)
    }

    func testAFailedEvictionIsSkippedAndTheRestContinue() throws {
        try file("A_2026-01-01_0000_full.tar.zst", bytes: 10)
        try file("A_2026-01-02_0000_inc.tar.zst", bytes: 20)
        struct Busy: Error {}
        let report = CloudEviction.evictUploaded(in: dir, status: { _ in self.ready }, evict: { url in
            if url.lastPathComponent.hasPrefix("A_2026-01-01") { throw Busy() }
        })
        XCTAssertEqual(report, CloudEviction.Report(evicted: 1, bytes: 20))
    }

    func testMissingFolderIsHarmless() {
        let report = CloudEviction.evictUploaded(in: dir.appendingPathComponent("no-existe"), status: { _ in self.ready }, evict: { _ in XCTFail() })
        XCTAssertEqual(report, CloudEviction.Report())
    }
}
