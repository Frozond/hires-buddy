import Foundation
import Security

/// Installs the driver in the app bundle (`Contents/Resources/driver/build/HiResBuddy.driver`) with the `install.sh`
/// beside it, as root via an administrator password prompt.
enum DriverInstaller {
    enum Failure: Error, CustomStringConvertible {
        case notBundled
        case failed(String)

        var description: String {
            switch self {
            case .notBundled: return "This build doesn't include the driver: run driver/build.sh, then scripts/bundle.sh"
            case .failed(let why): return "Installation failed: \(why)"
            }
        }
    }

    static func install() async throws {
        guard let source = Bundle.main.resourceURL?.appendingPathComponent("driver"),
              FileManager.default.fileExists(atPath: source.appendingPathComponent("install.sh").path) else {
            throw Failure.notBundled
        }
        try await Task.detached { try install(from: source, asRoot: runAsRoot) }.value
    }

    /// `asRoot` runs a shell command as root, once the user has given the password.
    static func install(from source: URL, asRoot: (String) throws -> Void) throws {
        // Root cannot read ~/Downloads, ~/Desktop or ~/Documents (TCC): it gets a copy from the temporary directory.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hiresbuddy-driver-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let command: String
        do {
            // Whatever this user can write, any of their programs can change while the password prompt is open. So
            // root gets the script itself, not a file to run, and the script refuses a driver other than this one.
            let script = try String(contentsOf: source.appendingPathComponent("install.sh"), encoding: .utf8)
            let driver = source.appendingPathComponent("build/HiResBuddy.driver")
            let requirement = try designatedRequirement(of: driver)
            let copy = folder.appendingPathComponent("HiResBuddy.driver")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: driver, to: copy)
            command = ["/bin/sh", "-c", script, "install.sh", copy.path, requirement].map(quoted).joined(separator: " ")
        } catch { throw Failure.failed("\(error)") }
        try asRoot(command)
    }

    /// The code requirement only this driver meets. It is signed ad hoc, so that is its hash, for each architecture.
    private static func designatedRequirement(of driver: URL) throws -> String {
        func check(_ status: OSStatus) throws {
            if status != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
        var code: SecStaticCode?
        try check(SecStaticCodeCreateWithPath(driver as CFURL, [], &code))
        var requirement: SecRequirement?
        try check(SecCodeCopyDesignatedRequirement(code!, [], &requirement))
        var text: CFString?
        try check(SecRequirementCopyString(requirement!, [], &text))
        return text! as String
    }

    /// `argument` as one word of a shell command.
    private static func quoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runAsRoot(_ command: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "on run argv",
                             "-e", "do shell script (item 1 of argv) with administrator privileges",
                             "-e", "end run", command]
        let stderr = Pipe()
        process.standardError = stderr
        do { try process.run() } catch { throw Failure.failed("\(error)") }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw Failure.failed(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
