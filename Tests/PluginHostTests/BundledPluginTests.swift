import Foundation
import PluginKit
import Testing
@testable import PluginHost

private final class Here {}

@Suite(.endsWhenStuck) struct BundledPluginTests {
    /// The program built for the app, with the manifest it ships with.
    @Test(arguments: BundledPlugins.ids) func answersTheGreetingAsItsManifestSays(_ id: String) async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let built = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
        let plugin = try Plugin(folder: root.appendingPathComponent("Plugins/\(id)"), programFolder: built)
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("bundled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }

        let connection = PluginConnection(plugin, dataFolder: data, appVersion: "0.0.0")
        defer { connection.stop() }
        let role = try #require(plugin.manifest.provides.keys.first)
        let unheard = PluginMethod(role: role, name: "no-such-method")
        #expect(
            await failure { try await connection.call(unheard) }
                == .refused(code: PluginMessage.methodNotFoundCode, message: "There is no method \(role)/no-such-method."))

        // The build of the app looks for this one, to put the app's version in its place.
        #expect(plugin.manifest.version == "0.0.0")
    }

    /// Its version is the app's, so the program has none of its own.
    @Test(arguments: BundledPlugins.ids) func answersWithTheVersionOfTheApp(_ id: String) throws {
        let program = Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appendingPathComponent(id)
        let greeting = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"api":1,"app":"4.5.6","dataFolder":"/tmp"}}"#
        let input = Pipe(), output = Pipe(), process = Process()
        process.executableURL = program
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data((greeting + "\n").utf8))
        try input.fileHandleForWriting.close()
        let line = try #require(try output.fileHandleForReading.readToEnd())
        let answer = try #require(PluginMessage(line: line.prefix { $0 != UInt8(ascii: "\n") }))
        #expect(try answer.result?.decoded(as: PluginIntroduction.self) == .init(api: 1, id: id, version: "4.5.6"))
    }

    /// More at once than Swift has threads: asked on those, they never end.
    @Test func manySignatureChecksAtOnceAllEnd() async throws {
        // An app with files beside its program: a lone program is checked without other threads.
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("checked-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        for folder in ["MacOS", "Resources"] {
            try FileManager.default.createDirectory(
                at: app.appendingPathComponent("Contents/\(folder)"), withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: "/usr/bin/true"), to: app.appendingPathComponent("Contents/MacOS/T"))
        try Data("a".utf8).write(to: app.appendingPathComponent("Contents/Resources/a.txt"))
        let info = ["CFBundleExecutable": "T", "CFBundleIdentifier": "com.example.t", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        #expect(try Tool.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path], timeLimit: 15).status == 0)

        let problems = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount * 4 {
                group.addTask {
                    var problem: String?
                    for _ in 0..<50 where problem == nil {
                        problem = await BundledPlugins.ask { BundledPlugins.problem(in: app) }
                    }
                    return problem
                }
            }
            return await group.reduce(into: [String]()) { if let problem = $1 { $0.append(problem) } }
        }
        #expect(problems.isEmpty)
    }
}
