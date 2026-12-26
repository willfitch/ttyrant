import Foundation
import TTYrantKit

/// A plugin unpacked from an archive and checked, but not installed yet.
public struct PluginPackage: Identifiable, Sendable {
    public let id = UUID()
    public let plugin: Plugin
    /// Set when Apple vouches for who signed all of its programs.
    public let developer: PluginDeveloper?
    /// Why a pattern of the plugin's will not be used, by its index.
    public let refusals: [Int: TicketMatcher.Refusal]
    /// The one with its id that is there now, which it would replace.
    public let installed: Installed?
    /// Holds the unpacked archive, and nothing else.
    let staging: URL

    public struct Installed: Equatable, Sendable {
        /// Nil when its manifest cannot be read.
        public var version: String?
        public var developer: PluginDeveloper?
    }

    /// The verified developer of the installed one, when this is not known to be from them too.
    public var formerDeveloper: PluginDeveloper? {
        guard let former = installed?.developer, former.team != developer?.team else { return nil }
        return former
    }
}

/// Installs plugins from archives. Most plugins are code that runs as the user,
/// so `examine` starts none of it, and `install` is for after the user agreed.
/// Everything here reads and writes files: not for the main thread.
public struct PluginInstaller: Sendable {
    static let receiptName = ".ttyrant-install.json"

    let folders: PluginFolders
    /// Whether the app can draw this, which takes AppKit to know.
    let isPicture: @Sendable (Data) -> Bool
    var interpreters = PluginInterpreters.standard
    /// Stands in for Apple's word in tests.
    var signer: @Sendable (URL) throws -> PluginDeveloper? = PluginSignature.developer
    var isNotarized: @Sendable (URL) -> Bool = PluginSignature.isNotarized

    public init(folders: PluginFolders, isPicture: @escaping @Sendable (Data) -> Bool = { _ in true }) {
        self.folders = folders
        self.isPicture = isPicture
    }

    private struct Receipt: Codable {
        var developer: PluginDeveloper?
    }

    /// Unpacks a zip archive and checks what is in it. `taken` are the ids of
    /// plugins that were not installed from a file, which none can replace.
    public func examine(_ archive: URL, taken: Set<String> = []) throws -> PluginPackage {
        let staging = folders.incoming.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try PrivateFiles.createFolder(at: staging)
            let folder = try unpack(archive, in: staging)
            let plugin = try Plugin(folder: folder)
            guard let logo = plugin.logo(), isPicture(logo) else {
                throw PluginManifest.Problem.invalid("Its icon, \(plugin.manifest.logo), is not a picture TTYrant can show.")
            }
            if let problem = plugin.manifest.accountProblem { throw problem }
            let id = plugin.manifest.id
            guard !taken.contains(id) else {
                throw PluginManifest.Problem("TTYrant already has a plugin with the id \(id), which a file cannot replace.")
            }
            let program =
                plugin.manifest.program == nil
                ? nil : try plugin.command(interpreters: interpreters).last.map(URL.init(fileURLWithPath:))
            return PluginPackage(
                plugin: plugin, developer: try check(folder, program: program, isScript: plugin.manifest.interpreter != nil),
                refusals: TicketMatcher(plugin.manifest.ticketPatterns).refusals, installed: installed(id), staging: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// The plugin's folder in the unpacked archive.
    private func unpack(_ archive: URL, in staging: URL) throws -> URL {
        // `unzip` leaves such paths out or makes them harmless. An archive that has any is not to be trusted with the rest.
        let list = try Tool.run("/usr/bin/unzip", ["-Z1", archive.path])
        guard list.status == 0 else { throw PluginManifest.Problem("It is not a zip archive, or it is damaged.") }
        for path in list.output.split(separator: "\n") where path.hasPrefix("/") || path.split(separator: "/").contains("..") {
            throw PluginManifest.Problem("The archive tries to write outside its own folder.")
        }
        // An empty password, or it asks for one.
        let unpacked = try Tool.run("/usr/bin/unzip", ["-qq", "-o", "-P", "", archive.path, "-d", staging.path])
        guard unpacked.status == 0 else {
            throw PluginManifest.Problem("The archive could not be unpacked. It may be damaged or have a password.")
        }
        // A folder without the first could be neither checked nor removed. The rest is as for all the app keeps.
        _ = try Tool.run("/bin/chmod", ["-R", "u+rwX,go-rwx", staging.path])

        // What Finder adds to the archives it makes.
        try? FileManager.default.removeItem(at: staging.appendingPathComponent("__MACOSX"))
        let found = try FileManager.default.contentsOfDirectory(
            at: staging, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
        let candidates = [staging] + (found.count == 1 ? found : [])
        guard
            let folder = candidates.first(where: {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent(PluginManifest.fileName).path)
            }), (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true
        else {
            throw PluginManifest.Problem.invalid("There is no \(PluginManifest.fileName) at the top of the archive or in its only folder.")
        }
        return folder
    }

    /// Refuses links that lead out and native programs that are not signed or
    /// were changed since. Returns who made it, when Apple vouches for that.
    private func check(_ folder: URL, program: URL?, isScript: Bool) throws -> PluginDeveloper? {
        let root = folder.resolvingSymlinksInPath().path
        var signers: [PluginDeveloper?] = []
        var programs: [URL] = []
        for file in try files(in: folder) {
            let name = file.lastPathComponent
            let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if values.isSymbolicLink == true {
                guard file.resolvingSymlinksInPath().path.hasPrefix(root + "/") else {
                    throw PluginManifest.Problem("The archive has a link to something outside its own folder, \(name).")
                }
            } else if values.isRegularFile == true, PluginSignature.isNative(file) {
                do {
                    signers.append(try signer(file))
                    programs.append(file)
                } catch PluginSignature.Problem.unsigned {
                    throw PluginManifest.Problem(
                        """
                        It contains a program, “\(name)”, without a code signature. Apple requires every program to be \
                        signed, and macOS does not run one that is not. Ask the plugin’s developer for a signed version.
                        """)
                } catch {
                    throw PluginManifest.Problem(
                        """
                        It contains a program, “\(name)”, that was changed after its developer signed it. It may be damaged \
                        or tampered with. Download the plugin again from its developer.
                        """)
                }
            }
        }
        // A signature on a library says nothing of the script that uses it, or of a plugin that is only data.
        guard !isScript, let program, PluginSignature.isNative(program), let first = signers.first, let developer = first,
            signers.allSatisfy({ $0?.team == developer.team }), programs.allSatisfy(isNotarized)
        else { return nil }
        return developer
    }

    /// All that is in a folder, without following links. Throws rather than leave something out.
    private func files(in folder: URL) throws -> [URL] {
        var problem: (any Error)?
        let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) { _, error in
            problem = error
            return false
        }
        let files = (all?.allObjects ?? []).compactMap { $0 as? URL }
        if let problem { throw problem }
        return files
    }

    /// Puts it in place of the one that is there, which must not be running.
    /// When that fails, the old one stays.
    public func install(_ package: PluginPackage) throws {
        let files = FileManager.default
        let folder = package.plugin.folder
        // macOS does not start a program from a browser's download that is not notarized. The user
        // has been told what it is and agreed, so the mark goes.
        for file in [folder] + (try self.files(in: folder)) {
            _ = removexattr(file.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
        // In the plugin's folder, so that the two are never out of step.
        let receipt = try JSONEncoder().encode(Receipt(developer: package.developer))
        let receiptFile = folder.appendingPathComponent(Self.receiptName)
        try? files.removeItem(at: receiptFile)
        try PrivateFiles.write(FileFormat.pluginInstall.stamped(receipt), to: receiptFile)

        try PrivateFiles.createFolder(at: folders.installed)
        let place = folders.installed.appendingPathComponent(package.plugin.manifest.id, isDirectory: true)
        // An update trades places with the old one in one step, which then goes with the rest.
        let how = files.fileExists(atPath: place.path) ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        guard renamex_np(folder.path, place.path, how) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        discard(package)
    }

    /// For when the user did not agree.
    public func discard(_ package: PluginPackage) {
        try? FileManager.default.removeItem(at: package.staging)
    }

    /// Removes an installed plugin, its data and its logs. It must not be running.
    public func remove(_ id: String) throws {
        let files = FileManager.default
        try files.removeItem(at: folders.installed.appendingPathComponent(id))
        let log = PluginLog(url: folders.log(id))
        for left in [folders.data(id), folders.blanks(id), log.url, log.previousURL] { try? files.removeItem(at: left) }
    }

    /// What a crash of the app left half done.
    public func clearIncoming() {
        try? FileManager.default.removeItem(at: folders.incoming)
    }

    private func installed(_ id: String) -> PluginPackage.Installed? {
        let folder = folders.installed.appendingPathComponent(id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return .init(version: (try? Plugin(folder: folder))?.manifest.version, developer: Self.developer(of: folder))
    }

    /// The verified developer of an installed plugin, as found when it was installed.
    public static func developer(of folder: URL) -> PluginDeveloper? {
        let data = try? Data(contentsOf: folder.appendingPathComponent(receiptName))
        guard let body = FileFormat.pluginInstall.read(data).body else { return nil }
        return (try? JSONDecoder().decode(Receipt.self, from: body))?.developer
    }
}
