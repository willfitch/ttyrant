import AppKit
import SwiftTermEngine
import TerminalEngine
import TTYrantKit

/// One terminal: an engine drawing the screen and the shell behind it.
@MainActor
final class TerminalPane: NSObject, Pane, TerminalEngineDelegate {
    let engine: any TerminalEngine
    private var process: PTYProcess?
    private var reportedDirectory: String?
    /// What the shell is running, from its shell integration's marks. Idle
    /// for good in a shell without the integration, which sends none.
    private(set) var command = CommandStatus()

    private(set) var title = "Shell"
    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?
    var onNotification: ((_ title: String, _ body: String) -> Void)?
    /// The user Command-clicked a directory in the output.
    var onOpenDirectory: ((_ path: String) -> Void)?
    /// The user asked to split this pane, with a command to run in the new one or none.
    var onSplit: ((_ axis: SplitAxis, _ command: String?) -> Void)?
    /// The shell is back at its prompt.
    var onPromptStarted: (() -> Void)?
    /// The pane is closing.
    var onTerminate: (() -> Void)?
    /// A command started or ended.
    var onCommandChange: (() -> Void)?

    /// The engine's view with a margin around it, in the terminal's background color.
    private let padded = PaddedView()
    var view: NSView { padded }
    var keyView: NSView { engine.view }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    /// The pane's number and title in its tab's broadcast bar, and whether the bar
    /// sends to it; nil while the bar is closed.
    var broadcastChip: (number: Int, title: String, isTarget: Bool)? {
        get { padded.broadcastChip }
        set { padded.broadcastChip = newValue }
    }
    var onBroadcastChipClick: (() -> Void)? {
        get { padded.onBroadcastChipClick }
        set { padded.onBroadcastChipClick = newValue }
    }
    var isBusy: Bool { hasForegroundJob }
    var busyWith: String? { process?.foregroundJobName }
    /// Whether a Claude the user can talk to holds the terminal.
    var runsClaude: Bool { process?.foregroundArguments.map(ClaudeCommand.isSession) ?? false }
    /// The host the shell's `ssh` connects to, when its arguments name one.
    var sshHost: String? { process?.foregroundSSHHost }
    var savedKind: String? { nil }
    var savedSettings: [String: String]? { nil }
    func viewDidAttach() { engine.viewDidAttach() }

    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
        onNotification = nil
        onOpenDirectory = nil
        onSplit = nil
        onPromptStarted = nil
        onTerminate = nil
        onCommandChange = nil
        onBroadcastChipClick = nil
    }

    /// Run before a pane's shell starts, to have the shell integration in
    /// place. Set by the app; a test's panes leave the disk alone.
    static var beforeStart: () -> Void = {}

    /// Typed at the shell's first prompt, then forgotten.
    private var startupCommand: String?
    /// Whether Return is pressed after it.
    private let runsStartupCommand: Bool

    /// `replaying` is a closed pane's transcript (see `TerminalEngine.transcript`):
    /// drawn first, under a mark, so a reopened tab looks as it was left.
    /// `extraEnvironment` is for this shell alone, and is not kept.
    init(
        id: PaneID, directory: String?, appearance: Appearance, startupCommand: String? = nil,
        runsStartupCommand: Bool = true, extraEnvironment: [String: String] = [:], replaying transcript: String? = nil
    ) {
        // The one line that picks the emulator.
        engine = SwiftTermEngine(cursor: appearance.terminalCursor)
        self.startupCommand = startupCommand
        self.runsStartupCommand = runsStartupCommand
        super.init()
        engine.delegate = self
        padded.content = engine.view
        // Files dropped on the pane are named at the cursor, as if pasted:
        // Claude takes an image that way, a shell a path.
        padded.onDrop = { [weak self] paths in
            guard let self else { return }
            engine.paste(text: paths.map(ShellQuote.escaped).joined(separator: " ") + " ")
            padded.window?.makeFirstResponder(engine.view)
        }
        apply(appearance)
        if let transcript {
            engine.feed(Array((transcript + "\u{1b}[0;2m— reopened —\u{1b}[0m\r\n").utf8)[...])
        }
        start(id: id, directory: directory, extraEnvironment: extraEnvironment)
        if startupCommand != nil {
            Task { [weak self] in await Self.runStartupCommandUnannounced(in: { self }) }
        }
    }

    /// The shells that read their prompt with a line editor.
    private static let editingShells: Set<String> = ["bash", "fish", "zsh"]

    /// A shell without our integration announces no prompt. After time to
    /// start, its line editor says when it is there: until then what is typed
    /// goes to whatever its startup files run, such as a question they ask.
    /// Any other shell may have no line editor, and is typed to anyway.
    private static func runStartupCommandUnannounced(in pane: () -> TerminalPane?) async {
        try? await Task.sleep(for: .seconds(3))
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        if editingShells.contains((shell as NSString).lastPathComponent) {
            while let process = pane()?.process, pane()?.startupCommand != nil, process.isRunning, !process.isEditingLine {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        pane()?.runStartupCommand()
    }

    /// The prompt is announced just before the shell's line editor starts. What
    /// is typed in between is shown twice: by the terminal, then by the editor.
    private func runStartupCommandOnceRead() {
        guard startupCommand != nil else { return }
        Task { [weak self] in
            for _ in 0..<200 {
                guard self?.process?.echoesInput == true else { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            self?.runStartupCommand()
        }
    }

    private func runStartupCommand() {
        guard let command = startupCommand else { return }
        startupCommand = nil
        send(text: runsStartupCommand ? command + "\r" : command)
    }

    private func start(id: PaneID, directory: String?, extraEnvironment: [String: String]) {
        Self.beforeStart()
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "ttyrant"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }

        let shell = environment["SHELL"] ?? "/bin/zsh"
        environment = ShellIntegration.standard.environment(environment, shell: shell, paneID: id.rawValue.uuidString)
        environment.merge(extraEnvironment) { $1 }
        let launch = PTYProcess.Launch(
            executable: shell,
            arguments: ShellIntegration.standard.arguments(shell: shell),
            environment: environment,
            directory: Self.existing(directory) ?? NSHomeDirectory())
        do {
            // Output is parsed on its own queue: on the main one a flood (a
            // big `cat`, a busy agent) stalled typing and drawing in every pane.
            process = try PTYProcess(
                launch,
                outputQueue: DispatchQueue(label: "ttyrant.pty.output", qos: .userInitiated),
                onOutput: { [engine] bytes in engine.feed(bytes) },
                onExit: { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.onClose?()
                    }
                })
        } catch {
            engine.feed(Array("Could not start \(shell): \(error)\r\n".utf8)[...])
        }
    }

    /// The directory, when it is still there: a saved one may be gone.
    private static func existing(_ directory: String?) -> String? {
        var isDirectory: ObjCBool = false
        guard let directory, FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return directory
    }

    /// Where the shell is now: what it reported, or what the kernel says.
    var currentDirectory: String? {
        reportedDirectory ?? process?.currentDirectory
    }

    /// True while a command is running in the shell.
    var hasForegroundJob: Bool { process?.hasForegroundJob ?? false }

    func apply(_ appearance: Appearance) {
        engine.setFont(appearance.font)
        func color(_ hex: String) -> NSColor { NSColor(hex: hex) ?? .gray }
        // The terminal paints its own default background, see-through when
        // asked; its text, and cells a program colors, stay solid.
        let background = color(appearance.backgroundHex)
            .withAlphaComponent(appearance.theme.backgroundOpacity)
        engine.setColors(
            foreground: color(appearance.textHex),
            background: background,
            cursor: appearance.cursorHex.flatMap(NSColor.init(hex:)),
            selection: color(appearance.selectionHex),
            selectedText: color(appearance.selectionTextHex),
            palette: appearance.ansiHexes.map(color))
        engine.setCursor(appearance.terminalCursor)
        engine.setDrawsBoldText(appearance.terminalFont.bold)
        engine.setCopiesOnSelect(appearance.copyOnSelect)
        engine.setScrollback(appearance.scrollbackLimit)
        padded.edgeColor = background
    }

    func send(text: String) {
        process?.write(Array(text.utf8)[...])
    }

    /// Runs a command at the shell's prompt, in `directory`. What was typed
    /// there and not run is cleared first (Control-U).
    func run(_ command: String, in directory: String) {
        let move = directory == currentDirectory ? "" : "cd \(ShellQuote.escaped(directory)) && "
        runAtPrompt(move + command)
    }

    /// Runs a command at the shell's prompt, where the shell is.
    func runAtPrompt(_ command: String) {
        send(text: "\u{15}\(command)\r")
    }

    func clear() {
        engine.clear()
        // Form feed makes the shell, or a full-screen program, draw itself again.
        process?.write([0x0c])
    }

    func terminate() {
        onTerminate?()
        process?.terminate()
    }

    // MARK: TerminalEngineDelegate

    func terminalEngine(_ engine: any TerminalEngine, send bytes: ArraySlice<UInt8>) {
        process?.write(bytes)
    }

    func terminalEngine(_ engine: any TerminalEngine, didResizeTo columns: Int, rows: Int) {
        process?.resize(columns: columns, rows: rows)
    }

    func terminalEngine(_ engine: any TerminalEngine, didChangeTitle title: String) {
        self.title = title.isEmpty ? "Shell" : title
        onTitleChange?()
    }

    func terminalEngine(_ engine: any TerminalEngine, didChangeDirectory directory: String?) {
        if let directory {
            reportedDirectory = directory.hasPrefix("file://") ? URL(string: directory)?.path : directory
        } else {
            reportedDirectory = nil
        }
        onDirectoryChange?()
    }

    func terminalEngine(_ engine: any TerminalEngine, didPostNotification title: String, body: String) {
        onNotification?(title, body)
    }

    func terminalEngine(_ engine: any TerminalEngine, didReceive event: ShellEvent) {
        switch event {
        case .promptStarted:
            onPromptStarted?()
            runStartupCommandOnceRead()
        case .commandStarted:
            command.commandStarted(at: Date())
            onCommandChange?()
        case .commandFinished(let exitCode):
            command.commandFinished(exitCode: exitCode, at: Date())
            onCommandChange?()
        }
    }

    func terminalEngineDidRingBell(_ engine: any TerminalEngine) {
        NSSound.beep()
    }

    func terminalEngine(_ engine: any TerminalEngine, didRequestOpenDirectory path: String) {
        onOpenDirectory?(path)
    }
}

/// Keeps the text off the pane's edges.
final class PaddedView: NSView {
    static let padding: CGFloat = 8
    /// How far the content sits inside the edges: `padding`, unless the
    /// content pads itself, as a query tab does to run its grid to the edges.
    var contentInset: CGFloat = PaddedView.padding {
        didSet { needsLayout = true }
    }

    var content: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content { addSubview(content) }
            needsLayout = true
        }
    }

    /// The terminal's background, which the padding continues. A solid one
    /// fills the whole view, behind the terminal too. A see-through one
    /// goes around the terminal only: under it, it would show twice over.
    var edgeColor = NSColor.black {
        didSet {
            paintEdge()
            // System parts in the pane, such as buttons and secondary text, go
            // by what they are drawn on and not by the window's panels.
            let isLight = edgeColor.hex.flatMap(RGB.init(hex:))?.isLight ?? false
            appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
            focusRing.strokeColor = NSColor.part(.keyboardOutline, on: .center).cgColor
            chip?.paintChrome()
        }
    }

    private let edge = CAShapeLayer()

    /// Called with the paths of the files dropped on the pane.
    var onDrop: (([String]) -> Void)?

    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]

    /// The files a drag carries, or nil when it carries none.
    private func files(in pasteboard: NSPasteboard) -> [String]? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let urls, !urls.isEmpty else { return nil }
        return urls.map(\.path)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let pasteboard = sender.draggingPasteboard
        return files(in: pasteboard) != nil || pasteboard.availableType(from: Self.imageTypes) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        if let files = files(in: pasteboard) {
            onDrop?(files)
            return true
        }
        // A picture with no file behind it, as dragged out of a browser or
        // off a screenshot's thumbnail: it is given one, so that there is a
        // path to name.
        guard let type = pasteboard.availableType(from: Self.imageTypes), let data = pasteboard.data(forType: type),
            let image = NSBitmapImageRep(data: data), let png = image.representation(using: .png, properties: [:])
        else { return false }
        guard let file = try? DroppedImages.save(png: png) else { return false }
        onDrop?([file.path])
        return true
    }

    /// Whether the pane is marked as the one the keyboard goes to: a line
    /// around it, in the padding, clear of the text. For a tab with
    /// several panes; one alone needs no telling apart.
    var showsFocus = false {
        didSet {
            guard showsFocus != oldValue else { return }
            focusRing.isHidden = !showsFocus
        }
    }

    private let focusRing = CAShapeLayer()

    /// In the top right corner while the tab's broadcast bar is open.
    var broadcastChip: (number: Int, title: String, isTarget: Bool)? {
        didSet {
            guard let broadcastChip else {
                chip?.removeFromSuperview()
                chip = nil
                return
            }
            let chip = chip ?? BroadcastChip()
            if chip.superview == nil {
                chip.onClick = { [weak self] in self?.onBroadcastChipClick?() }
                // Over the terminal's own layer, as the focus ring is.
                chip.layer?.zPosition = 2
                addSubview(chip)
                self.chip = chip
                needsLayout = true
            }
            chip.number = broadcastChip.number
            chip.title = broadcastChip.title
            chip.isTarget = broadcastChip.isTarget
        }
    }
    var onBroadcastChipClick: (() -> Void)?
    private var chip: BroadcastChip?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        edge.fillRule = .evenOdd
        edge.actions = ["path": NSNull(), "fillColor": NSNull()]
        layer?.addSublayer(edge)
        focusRing.fillColor = nil
        focusRing.strokeColor = NSColor.part(.keyboardOutline, on: .center).cgColor
        focusRing.lineWidth = 1.5
        focusRing.isHidden = true
        // Over the terminal's own layer, whatever order they were added in.
        focusRing.zPosition = 1
        focusRing.actions = ["path": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(focusRing)
        registerForDraggedTypes([.fileURL] + Self.imageTypes)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // The accent color is the user's to change while the app runs.
        focusRing.strokeColor = NSColor.part(.keyboardOutline, on: .center).cgColor
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        content?.frame = bounds.insetBy(dx: min(contentInset, bounds.width / 2), dy: min(contentInset, bounds.height / 2))
        paintEdge()
        // Rounded and held off the edge, so that the island's own rounded
        // corners do not cut into it.
        let line = bounds.insetBy(dx: 2.5, dy: 2.5)
        focusRing.frame = bounds
        if let chip {
            let size = BroadcastChip.size
            chip.frame = NSRect(x: bounds.maxX - size.width - 6, y: bounds.maxY - size.height - 6, width: size.width, height: size.height)
        }
        focusRing.path = line.width > 12 && line.height > 12
            ? CGPath(roundedRect: line, cornerWidth: 6, cornerHeight: 6, transform: nil) : nil
    }

    private func paintEdge() {
        let solid = edgeColor.alphaComponent >= 1
        layer?.backgroundColor = solid ? edgeColor.cgColor : NSColor.clear.cgColor
        edge.isHidden = solid
        guard !solid else { return }
        let path = CGMutablePath()
        path.addRect(bounds)
        if let content { path.addRect(content.frame) }
        edge.frame = bounds
        edge.path = path
        edge.fillColor = edgeColor.cgColor
    }
}
