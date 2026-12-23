import XCTest
@testable import Respaldo

/// Traer de iCloud antes de leer: esperar lo que haga falta y no confundir una descarga lenta con una copia dañada.
final class CloudDownloadTests: XCTestCase {
    var file: URL!
    private var clock = Date(timeIntervalSince1970: 0)
    private var starts = 0

    override func setUpWithError() throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("respaldo-test-\(UUID().uuidString).tar.zst")
        try Data(repeating: 7, count: 1000).write(to: file)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: file) }

    /// Sistema simulado con reloj propio: el archivo llega a los `arrives` segundos.
    private func system(arrives: TimeInterval, problem: @escaping (TimeInterval) -> Error? = { _ in nil }, free: Int64 = 1_000_000) -> CloudDownload.System {
        CloudDownload.System(isRemote: { _ in self.clock.timeIntervalSince1970 < arrives },
                             start: { _ in self.starts += 1 },
                             problem: { _ in problem(self.clock.timeIntervalSince1970) },
                             freeSpace: { _ in free },
                             now: { self.clock },
                             wait: { self.clock += $0 })
    }

    func testLocalFileIsNotRequested() throws {
        try CloudDownload.ensureLocal(file, system: system(arrives: 0))
        XCTAssertEqual(starts, 0)
        try CloudDownload.ensureLocal(file)   // sistema real: un archivo normal no está en iCloud
    }

    func testWaitsLongerThanTheSystemReadTimeout() throws {
        try CloudDownload.ensureLocal(file, system: system(arrives: 170))
        XCTAssertEqual(clock.timeIntervalSince1970, 170)
        XCTAssertGreaterThan(starts, 1)
    }

    func testGivesUpWithoutBlamingTheBackup() {
        XCTAssertThrowsError(try CloudDownload.ensureLocal(file, system: system(arrives: .infinity))) {
            guard case CloudDownload.DownloadError.timedOut = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue($0.localizedDescription.contains("no está dañada"))
        }
    }

    func testBriefProblemIsForgivenAndPersistentOneIsNot() throws {
        let offline = URLError(.notConnectedToInternet)
        try CloudDownload.ensureLocal(file, system: system(arrives: 200) { $0 < 60 ? offline : nil })
        clock = Date(timeIntervalSince1970: 0)
        XCTAssertThrowsError(try CloudDownload.ensureLocal(file, system: system(arrives: 500) { _ in offline })) {
            guard case CloudDownload.DownloadError.failed = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertLessThan(clock.timeIntervalSince1970, 130)
    }

    func testNoSpaceFailsBeforeDownloading() {
        XCTAssertThrowsError(try CloudDownload.ensureLocal(file, system: system(arrives: 10, free: 999))) {
            guard case CloudDownload.DownloadError.noSpace(1000, 999) = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(starts, 0)
        // Dos copias que caben por separado pero no juntas.
        XCTAssertThrowsError(try CloudDownload.checkSpace(for: [file, file], system: system(arrives: 10, free: 1500)))
    }

    func testReadTimeoutIsRecognised() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        XCTAssertTrue(CloudDownload.isTimeout(NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSUnderlyingErrorKey: posix])))
        XCTAssertFalse(CloudDownload.isTimeout(NSError(domain: NSCocoaErrorDomain, code: 256)))
    }
}
