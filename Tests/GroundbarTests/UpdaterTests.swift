import XCTest
@testable import Groundbar

/// What an update depends on: which version is newer, and which page a notice may open.
final class UpdaterTests: XCTestCase {
    func testNewerVersions() {
        XCTAssertTrue(Updater.isNewer("0.10.1", than: "0.9.3"))
        XCTAssertTrue(Updater.isNewer("1.0", than: "0.9.9"))
        XCTAssertTrue(Updater.isNewer("0.8.1", than: "0.8"))
        XCTAssertFalse(Updater.isNewer("0.8.0", than: "0.8"))
        XCTAssertFalse(Updater.isNewer("0.7.9", than: "0.8.0"))
        XCTAssertFalse(Updater.isNewer("", than: "0.8.0"))
    }

    func testReleaseLinks() {
        func allowed(_ s: String) -> Bool { Updater.isReleaseLink(URL(string: s)!) }
        XCTAssertTrue(allowed("https://github.com/umb-maker/GroundBar/releases/tag/v0.8.0"))
        XCTAssertFalse(allowed("http://github.com/umb-maker/GroundBar/releases"))
        XCTAssertFalse(allowed("https://github.com/someone-else/GroundBar/releases"))
        XCTAssertFalse(allowed("https://github.com.example.com/umb-maker/groundbar/releases"))
        XCTAssertFalse(allowed("https://github.com@example.com/umb-maker/groundbar/releases"))
    }
}
