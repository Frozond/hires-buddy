import XCTest
@testable import HiResBuddyCore

/// `DriverInstaller` with the real `driver/install.sh`, on a temporary folder instead of the system's. What it would run
/// as root runs without: the commands that need it (and the audio restart) are stand-ins. `scripts/tests/
/// test_install_driver.py` tests the script itself.
final class DriverInstallerTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HiResBuddyTests.\(UUID())")
    /// As in the app: `install.sh` and `build/HiResBuddy.driver`.
    private var bundled: URL { folder.appendingPathComponent("it's bundled") }
    private var system: URL { folder.appendingPathComponent("HAL") }
    private var commands: URL { folder.appendingPathComponent("commands") }
    private var copiesBefore: Set<URL> = []

    override func setUpWithError() throws {
        for url in [bundled, system, commands] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = try String(contentsOf: repository.appendingPathComponent("driver/install.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("/Library/Audio/Plug-Ins/HAL"))
        try script.replacingOccurrences(of: "/Library/Audio/Plug-Ins/HAL", with: system.path)
            .write(to: bundled.appendingPathComponent("install.sh"), atomically: true, encoding: .utf8)
        try makeExecutable(bundled.appendingPathComponent("install.sh"))
        for (name, body) in ["id": "echo 0", "chown": "exit 0", "killall": "exit 0"] {
            let command = commands.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: command, atomically: true, encoding: .utf8)
            try makeExecutable(command)
        }
        try makeDriver("new", at: bundled.appendingPathComponent("build/HiResBuddy.driver"))
        try makeDriver("old", at: system.appendingPathComponent("HiResBuddy.driver"))
        copiesBefore = try copies()
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testInstallsTheBundledDriver() throws {
        try DriverInstaller.install(from: bundled, asRoot: run)
        XCTAssertEqual(try installedVersion(), "new")
    }

    func testAScriptSwappedDuringThePasswordPromptDoesNotRun() throws {
        let ran = folder.appendingPathComponent("the swapped script ran")
        try DriverInstaller.install(from: bundled) { command in
            for place in try copies().subtracting(copiesBefore).union([bundled]) {
                let script = place.appendingPathComponent("install.sh")
                try "#!/bin/sh\ntouch '\(ran.path)'\n".write(to: script, atomically: true, encoding: .utf8)
                try makeExecutable(script)
            }
            try run(command)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path))
        XCTAssertEqual(try installedVersion(), "new")
    }

    func testADriverSwappedDuringThePasswordPromptIsRefused() throws {
        XCTAssertThrowsError(try DriverInstaller.install(from: bundled) { command in
            let swapped = try drivers(in: copies().subtracting(copiesBefore).union([bundled]))
            XCTAssertEqual(swapped.count, 2, "the bundled driver and the copy root reads")
            for driver in swapped {
                try FileManager.default.removeItem(at: driver)
                try makeDriver("swapped", at: driver)
            }
            try run(command)
        })
        XCTAssertEqual(try installedVersion(), "old")
    }

    func testACancelledPromptLeavesNoCopyBehind() throws {
        XCTAssertThrowsError(try DriverInstaller.install(from: bundled) { _ in throw DriverInstaller.Failure.failed("cancelled") })
        XCTAssertEqual(try copies(), copiesBefore)
        XCTAssertEqual(try installedVersion(), "old")
    }

    // MARK: - Helpers

    /// Stands in for the password prompt: runs `command` as this user.
    private func run(_ command: String) throws {
        try launch("/bin/sh", "-c", command, path: "\(commands.path):/usr/bin:/bin")
    }

    private func launch(_ tool: String, _ arguments: String..., path: String = "/usr/bin:/bin") throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["PATH": path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw DriverInstaller.Failure.failed(text) }
    }

    private func makeExecutable(_ file: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    /// A signed bundle built like the real driver; `version` tells one from another.
    private func makeDriver(_ version: String, at url: URL) throws {
        let contents = url.appendingPathComponent("Contents")
        for name in ["MacOS", "Resources"] {
            try FileManager.default.createDirectory(at: contents.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let binary = contents.appendingPathComponent("MacOS/BlackHole")
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: binary)
        try makeExecutable(binary)
        let info = ["CFBundleExecutable": "BlackHole", "CFBundleIdentifier": "dev.hiresbuddy.driver", "CFBundlePackageType": "BNDL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try version.write(to: contents.appendingPathComponent("Resources/VERSION"), atomically: true, encoding: .utf8)
        try launch("/usr/bin/codesign", "--force", "--sign", "-", url.path)
    }

    private func installedVersion() throws -> String {
        try String(contentsOf: system.appendingPathComponent("HiResBuddy.driver/Contents/Resources/VERSION"), encoding: .utf8)
    }

    /// The installer's own folders in the temporary directory.
    private func copies() throws -> Set<URL> {
        let names = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
        return Set(names.filter { $0.hasPrefix("hiresbuddy-driver-") }.map { FileManager.default.temporaryDirectory.appendingPathComponent($0) })
    }

    private func drivers(in folders: Set<URL>) -> [URL] {
        folders.flatMap { folder in
            (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
                .filter { $0.lastPathComponent == "HiResBuddy.driver" }
        }
    }
}
