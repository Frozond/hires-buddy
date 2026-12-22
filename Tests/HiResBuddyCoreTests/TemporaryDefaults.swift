import XCTest

/// Settings for one test, kept in a temporary folder that goes away with this object. Opened by name instead, they
/// would leave a file in ~/Library/Preferences: macOS writes it again seconds after a test deletes it.
final class TemporaryDefaults {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HiResBuddyTests.\(UUID())")
    let defaults: UserDefaults

    init() {
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: folder.appendingPathComponent("settings").path)!
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

final class TemporaryDefaultsTests: XCTestCase {
    func testSettingsAreKeptInAFolderThatGoesAwayWithTheStore() throws {
        var settings: TemporaryDefaults? = TemporaryDefaults()
        let folder = try XCTUnwrap(settings).folder
        settings?.defaults.set("WH-1000XM4", forKey: "name")
        settings?.defaults.synchronize()   // the file is there now
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["settings.plist"])
        settings = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}
