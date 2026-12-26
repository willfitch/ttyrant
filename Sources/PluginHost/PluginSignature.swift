import Foundation
import Security
import TTYrantKit

/// Who signed a plugin's programs, as Apple vouches for it. It says who made
/// the plugin, not that it is safe.
public struct PluginDeveloper: Codable, Equatable, Sendable {
    public var name: String
    /// Apple's id for them. Names can change and need not be unique.
    public var team: String

    public init(name: String, team: String) {
        self.name = name
        self.team = team
    }
}

/// What can be said of a native program without running it.
enum PluginSignature {
    enum Problem: Error {
        case unsigned
        case altered
    }

    /// Whether macOS would load it as a program or a library, by its content.
    /// Object files and debug symbols are not run, and nobody signs them.
    static func isNative(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16), head.count == 16 else { return false }
        func number(_ offset: Int) -> UInt32 {
            head.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
        }
        let objectOrSymbols: Set<UInt32> = [1, 10]
        switch number(0) {
        case 0xcafe_babe, 0xcafe_babf:
            // Java classes begin the same way, with a version of 45 or more where the count is.
            return number(4) < 45
        case 0xcffa_edfe, 0xcefa_edfe:
            return !objectOrSymbols.contains(number(12).byteSwapped)
        case 0xfeed_facf, 0xfeed_face:
            return !objectOrSymbols.contains(number(12))
        default:
            return false
        }
    }

    private static let developerID = """
        anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """

    /// Who signed it with a Developer ID; nil for any other signature. Throws
    /// when it has none, or was changed since, in any of its architectures.
    static func developer(of program: URL) throws -> PluginDeveloper? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(program as CFURL, [], &code) == errSecSuccess, let code else {
            throw Problem.altered
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        switch SecStaticCodeCheckValidity(code, flags, nil) {
        case errSecSuccess: break
        case errSecCSUnsigned: throw Problem.unsigned
        default: throw Problem.altered
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
            let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        else { return nil }
        var information: CFDictionary?
        guard
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
            let information = information as? [String: Any],
            let team = information[kSecCodeInfoTeamIdentifier as String] as? String,
            let leaf = (information[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first,
            let summary = SecCertificateCopySubjectSummary(leaf) as String?
        else { return nil }
        // "Developer ID Application: Dana Example (TEAM123456)"
        var name = summary.replacingOccurrences(of: "Developer ID Application: ", with: "")
        if name.hasSuffix(" (\(team))") { name.removeLast(team.count + 3) }
        return PluginDeveloper(name: name, team: team)
    }

    /// Asks Apple, through `codesign`: the Security framework answers only
    /// from what this Mac has asked before, and says no for a program that is new to it.
    @Sendable static func isNotarized(_ program: URL) -> Bool {
        let result = try? Tool.run(
            "/usr/bin/codesign",
            ["--verify", "--strict", "--check-notarization", "-R", "=notarized", program.path], timeLimit: 15)
        return result?.status == 0
    }
}

/// Runs one of macOS's own programs and waits for it. Not for the main thread.
enum Tool {
    static func run(
        _ path: String, _ arguments: [String], timeLimit: TimeInterval? = nil
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        try process.run()
        if let timeLimit {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeLimit) {
                if process.isRunning { process.terminate() }
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
