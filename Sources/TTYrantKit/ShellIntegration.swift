import Foundation

/// The scripts TTYrant puts around the shell in each pane, and the
/// environment that makes the shell load them.
///
/// Three things come out of it. The shell reports its directory (OSC 7) and
/// when a command starts and ends (OSC 133). A `claude` typed by hand runs
/// our stand-in first, which adds TTYrant's settings to the real one. And
/// those settings have Claude note, per pane, which session is running.
public struct ShellIntegration: Sendable {
    /// The directory the scripts are written to.
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// False for a development build (`swift run`, a test run), which keeps
    /// what it stores apart from the installed app's.
    public static let isInstalledApp = Bundle.main.bundleIdentifier == "com.ttyrant.TTYrant"

    /// Where the running app keeps them. No spaces in the path: it goes on `PATH`.
    ///
    /// The installed app and a development build (`swift run`, a test run)
    /// get a directory each. The saved windows and the panes' Claude session
    /// files live here too, and two apps sharing them would open each
    /// other's windows and wipe each other's sessions.
    public static let standard = ShellIntegration(
        root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            isInstalledApp ? ".local/share/ttyrant" : ".local/share/ttyrant-dev"))

    /// Holds the `claude` stand-in; first on each pane's `PATH`.
    public var shimDirectory: URL { root.appendingPathComponent("bin") }
    /// What zsh is given as `ZDOTDIR` so that it reads our `.zshenv` first.
    public var zshDirectory: URL { root.appendingPathComponent("zsh") }
    /// What bash runs in place of its own startup files (see `bashStartup`).
    public var bashStartupFile: URL { root.appendingPathComponent("bash/startup.bash") }
    /// Put first on fish's `XDG_DATA_DIRS`, so fish runs the file in its
    /// `fish/vendor_conf.d` before the user's `config.fish`.
    public var fishDataDirectory: URL { root.appendingPathComponent("fish-data") }
    /// The settings the stand-in adds to every `claude` it starts.
    public var claudeSettings: URL { root.appendingPathComponent("claude-settings.json") }
    /// The same without `Interrupt`, for a Claude older than 2.1.335: those
    /// do not know that hook, and open a dialog about it at every start.
    var claudeSettingsWithoutInterrupt: URL { root.appendingPathComponent("claude-settings-without-interrupt.json") }
    /// One file per pane with a Claude session running in it, named after
    /// the pane, holding what Claude's `SessionStart` hook was given.
    public var sessionsDirectory: URL { root.appendingPathComponent("sessions") }
    private var sessionHook: URL { shimDirectory.appendingPathComponent("ttyrant-session") }
    /// The script that passes every hook call on to the app.
    private var agentHook: URL { shimDirectory.appendingPathComponent("ttyrant-hook") }
    /// The socket the app listens on for those calls (see `AgentListener`).
    public var agentSocket: URL { root.appendingPathComponent("agent.sock") }
    /// The hooks that tell the app what a session is doing.
    static let agentEvents = [
        "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
        "PermissionRequest", "PermissionDenied", "Notification", "Stop", "StopFailure", "Interrupt",
        "SubagentStart", "SubagentStop",
    ]
    /// What the session hooks, each quit and each launch did, a line each:
    /// the place to look when a session did not come back.
    public var restoreLog: URL { root.appendingPathComponent("restore.log") }

    /// Adds a line to the restore log.
    public func log(_ line: String) {
        // Test runs open and close windows of their own; keep them out of it.
        let process = ProcessInfo.processInfo.processName.lowercased()
        guard !process.contains("xctest"), !process.contains("testing") else { return }
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.colon))
        appendToRestoreLog("\(stamp) app \(line)\n")
    }

    /// Writes `text` at the end of the restore log, wherever that is by then:
    /// other threads and the session hook write there too. The lock keeps it
    /// out of a trim.
    func appendToRestoreLog(_ text: String) {
        let file = open(restoreLog.path, O_WRONLY | O_APPEND | O_CREAT | O_EXLOCK | O_CLOEXEC, 0o600)
        guard file >= 0 else { return }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try? handle.write(contentsOf: Data(text.utf8))
        try? handle.close()
    }

    /// How much of the restore log a trim keeps, in bytes: some days of heavy use.
    public static let restoreLogLimit = 1 << 20

    /// Cuts a restore log longer than `limit` bytes to the newest whole lines
    /// that fit in it. Gives whether it did.
    ///
    /// The file is rewritten in place, never replaced: a session hook may
    /// have it open and would go on writing to the old one. The hooks take no
    /// lock, so what they add meanwhile is picked up before the file is cut.
    /// Only a hook's line written between that last look and the cut is lost.
    ///
    /// `beforeLastLook` is for tests: it runs once the kept lines are moved.
    @discardableResult
    public func trimRestoreLog(to limit: Int = restoreLogLimit, beforeLastLook: () -> Void = {}) -> Bool {
        let file = open(restoreLog.path, O_RDWR | O_EXLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            guard size > UInt64(limit) else { return false }
            // From one byte early, to see whether a line starts right at the limit.
            var read = size - UInt64(limit) - 1
            try handle.seek(toOffset: read)
            guard let tail = try handle.readToEnd(), let lineEnd = tail.firstIndex(of: UInt8(ascii: "\n")) else { return false }
            read += UInt64(tail.count)

            var kept = Data(tail[(lineEnd + 1)...])
            var written: UInt64 = 0
            var looked = false
            while true {
                try handle.seek(toOffset: written)
                try handle.write(contentsOf: kept)
                written += UInt64(kept.count)
                if !looked { beforeLastLook() }
                looked = true
                try handle.seek(toOffset: read)
                guard let late = try handle.readToEnd(), !late.isEmpty else { break }
                read += UInt64(late.count)
                kept = late
            }
            try handle.truncate(atOffset: written)
            return true
        } catch {
            return false
        }
    }

    /// The settings every `claude` in a pane gets: hooks that keep the
    /// pane's session file, and hooks that report to the app.
    func claudeSettingsContents(events: [String] = agentEvents) -> String {
        func hook(_ script: URL, _ argument: String = "") -> [String: Any] {
            let command = "'\(script.path.replacingOccurrences(of: "'", with: "'\\''"))' \(argument)"
            return ["type": "command", "command": command.trimmingCharacters(in: .whitespaces), "timeout": 10]
        }
        var hooks: [String: [[String: Any]]] = [:]
        for event in events {
            hooks[event] = [["hooks": [hook(agentHook)]]]
        }
        // This one waits for the user's answer, for as long as Claude's own
        // prompt may stand.
        var ask = hook(agentHook, "ask")
        ask["timeout"] = 86400
        hooks["PermissionRequest"] = [["hooks": [ask]]]
        hooks["SessionStart"]?.insert(["hooks": [hook(sessionHook, "start")]], at: 0)
        hooks["SessionEnd"]?.insert(["hooks": [hook(sessionHook, "end")]], at: 0)
        // This one waits in the background for news to wake Claude with, for
        // up to a week. Only for a Claude new enough for `Interrupt`: older
        // ones have faults in such hooks, or do not know them and would wait.
        if events.contains("Interrupt") {
            var news = hook(agentHook, "news")
            news["asyncRewake"] = true
            news["timeout"] = 604_800
            hooks["Stop"]?.append(["hooks": [news]])
        }
        let settings: [String: Any] = ["hooks": hooks]
        let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data ?? Data("{}".utf8), as: UTF8.self) + "\n"
    }

    /// The Claude session running in a pane, if one is.
    public func claudeSession(inPane paneID: String) -> ClaudeSession? {
        let file = sessionsDirectory.appendingPathComponent("\(paneID).json")
        return (try? Data(contentsOf: file)).flatMap(ClaudeSession.init(hookPayload:))
    }

    /// Drops every pane's session file: they name panes of an earlier run.
    public func forgetClaudeSessions() {
        try? FileManager.default.removeItem(at: sessionsDirectory)
    }

    private var files: [(url: URL, contents: String, executable: Bool)] {
        [
            (shimDirectory.appendingPathComponent("claude"), Self.claudeShim, true),
            (sessionHook, Self.sessionHookScript, true),
            (agentHook, Self.agentHookScript, true),
            (claudeSettings, claudeSettingsContents(), false),
            (claudeSettingsWithoutInterrupt,
             claudeSettingsContents(events: Self.agentEvents.filter { $0 != "Interrupt" }), false),
            (zshDirectory.appendingPathComponent(".zshenv"), Self.zshenv, false),
            (zshDirectory.appendingPathComponent("integration.zsh"), Self.zshIntegration, false),
            (bashStartupFile, Self.bashStartup, false),
            (root.appendingPathComponent("bash/integration.bash"), Self.bashIntegration, false),
            (fishDataDirectory.appendingPathComponent("fish/vendor_conf.d/ttyrant.fish"), Self.fishIntegration, false),
        ]
    }

    /// Writes the scripts, replacing any that differ from this build's.
    public func install() throws {
        let manager = FileManager.default
        for file in files {
            try PrivateFiles.createFolder(at: file.url.deletingLastPathComponent())
            if (try? String(contentsOf: file.url, encoding: .utf8)) != file.contents {
                try file.contents.write(to: file.url, atomically: true, encoding: .utf8)
            }
            try manager.setAttributes([.posixPermissions: file.executable ? 0o700 : 0o600], ofItemAtPath: file.url.path)
        }
    }

    /// Writes the scripts again when any is missing.
    public func restore() throws {
        if !isInstalled { try install() }
    }

    public var isInstalled: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) }
    }

    /// `base` with what a pane's shell needs added. Without the scripts on
    /// disk only the pane id is added: pointing zsh at a directory that is
    /// not there would cost the user their own startup files.
    public func environment(_ base: [String: String], shell: String, paneID: String) -> [String: String] {
        var environment = base
        environment["TTYRANT_PANE_ID"] = paneID
        // Left over when the app itself was started from one of its panes.
        environment["TTYRANT_SHELL_DIR"] = nil
        // Left over when the app was started from a Claude session: the
        // stand-in would take every pane's claude for a nested one.
        environment["CLAUDECODE"] = nil
        guard isInstalled else { return environment }

        environment["TTYRANT_SHELL_DIR"] = root.path
        let shims = shimDirectory.path
        let rest = (base["PATH"] ?? "/usr/bin:/bin").split(separator: ":").filter { $0 != shims }
        environment["PATH"] = ([shims] + rest.map(String.init)).joined(separator: ":")

        switch Self.kind(of: shell) {
        case .zsh:
            environment["TTYRANT_ORIG_ZDOTDIR"] = base["ZDOTDIR"]
            environment["ZDOTDIR"] = zshDirectory.path
        case .bash where Self.bashReadsENV(shell):
            environment["TTYRANT_ORIG_ENV"] = base["ENV"]
            environment["ENV"] = bashStartupFile.path
        case .bash:
            environment["TTYRANT_BASH_LOGIN"] = "1"
        case .fish:
            environment["TTYRANT_ORIG_XDG_DATA_DIRS"] = base["XDG_DATA_DIRS"]
            // Unset means these two to fish; naming ours alone would lose them.
            let rest = base["XDG_DATA_DIRS"] ?? "/usr/local/share:/usr/share"
            environment["XDG_DATA_DIRS"] = fishDataDirectory.path + (rest.isEmpty ? "" : ":" + rest)
        case .other:
            break
        }
        return environment
    }

    /// The arguments a pane's shell starts with: a login shell, made to run
    /// our startup file where the shell needs more than its environment for it.
    public func arguments(shell: String) -> [String] {
        guard isInstalled, Self.kind(of: shell) == .bash else { return ["-l"] }
        // An interactive bash in POSIX mode runs the file ENV names, and
        // --noprofile keeps it from running the profiles first: our file runs
        // them, then loads the integration. bash 3.2, the one macOS ships,
        // reads ENV only when started as `sh`, so it gets our file as its
        // rcfile, which bash reads only when it is not a login shell; our
        // file runs the login shell's startup files instead.
        if Self.bashReadsENV(shell) { return ["--login", "--noprofile", "--posix"] }
        return ["--rcfile", bashStartupFile.path]
    }

    enum ShellKind { case zsh, bash, fish, other }

    static func kind(of shell: String) -> ShellKind {
        switch URL(fileURLWithPath: shell).lastPathComponent {
        case "zsh": .zsh
        case "bash": .bash
        case "fish": .fish
        default: .other
        }
    }

    private static let bashVersions = BashVersions()

    /// Whether this bash is 4 or later, which reads ENV in POSIX mode. Asked
    /// once per path: the answer costs a process.
    static func bashReadsENV(_ shell: String) -> Bool {
        bashVersions.major(of: shell) >= 4
    }

    // MARK: The scripts

    static let claudeShim = #"""
        #!/bin/sh
        # TTYrant's stand-in for `claude`. It runs the real one, the next on PATH,
        # with TTYrant's settings added. Claude takes one --settings value, so a
        # value given by the user is merged into ours and the flag is passed once.
        # An app started from the Dock gets launchd's PATH, and startup files
        # often leave out where Claude installs itself, so those folders are
        # searched after PATH.

        self_dir=$(cd "$(dirname "$0")" && pwd -P)

        real=
        old_ifs=$IFS
        IFS=:
        set -f
        for dir in $PATH:$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin; do
            [ -n "$dir" ] || continue
            [ -x "$dir/claude" ] && [ ! -d "$dir/claude" ] || continue
            [ "$(cd "$dir" 2>/dev/null && pwd -P)" = "$self_dir" ] && continue
            # Another TTYrant's stand-in (a dev build started from a pane of the
            # installed app has both on PATH): each would run the other forever.
            head -c 64 "$dir/claude" 2>/dev/null | LC_ALL=C grep -q "TTYrant's stand-in" && continue
            real=$dir/claude
            break
        done
        set +f
        IFS=$old_ifs

        if [ -z "$real" ]; then
            echo "ttyrant: there is no claude on PATH" >&2
            exit 127
        fi

        # Started by a Claude session (its Bash tool, a script, a subagent's
        # shell): not this pane's agent. Without the pane id the hooks report
        # nothing, so it cannot touch the pane's agent or its restore record.
        if [ -n "$CLAUDECODE" ]; then
            unset TTYRANT_PANE_ID
            exec "$real" "$@"
        fi

        # Whether a version such as "2.1.334 (Claude Code)" is older than 2.1.335.
        # One that does not read as a version is taken for a new one.
        lacks_interrupt() {
            old_ifs=$IFS
            IFS=.
            set -- ${1%%[!0-9.]*}
            IFS=$old_ifs
            [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] || return 1
            [ "$1" -eq 2 ] || { [ "$1" -lt 2 ]; return; }
            [ "$2" -eq 1 ] || { [ "$2" -lt 1 ]; return; }
            [ "$3" -lt 335 ]
        }

        # A Claude without the Interrupt hook opens a dialog at start when the
        # settings name it.
        ours=$self_dir/../claude-settings.json
        if lacks_interrupt "$("$real" --version </dev/null 2>/dev/null)"; then
            ours=$self_dir/../claude-settings-without-interrupt.json
        fi
        [ -r "$ours" ] || exec "$real" "$@"

        # A claude that prints its answer and exits would not exit while the hook
        # that waits for news is running. This tells that hook not to wait.
        unset TTYRANT_HEADLESS
        [ -t 1 ] || export TTYRANT_HEADLESS=1

        # Take the user's --settings out of the arguments.
        theirs=
        found=
        take=
        literal=
        for arg do
            shift
            if [ -n "$take" ]; then
                theirs=$arg
                found=1
                take=
                continue
            fi
            if [ -z "$literal" ]; then
                case $arg in
                    --) literal=1 ;;
                    -p | --print | -[a-zA-Z]*p*) export TTYRANT_HEADLESS=1 ;;
                    --settings) take=1; continue ;;
                    --settings=*) theirs=${arg#--settings=}; found=1; continue ;;
                esac
            fi
            set -- "$@" "$arg"
        done
        # A --settings with nothing after it: Claude's error to report, not ours.
        [ -z "$take" ] || exec "$real" "$@" --settings

        [ -n "$found" ] || exec "$real" --settings "$ours" "$@"

        # Objects merge key by key, lists are joined (so both sets of hooks run),
        # and for anything else the user's value wins.
        merge='
        def merge($a; $b):
            if ($a | type) == "object" and ($b | type) == "object" then
                reduce ($b | keys_unsorted[]) as $k ($a;
                    .[$k] = (if has($k) then merge(.[$k]; $b[$k]) else $b[$k] end))
            elif ($a | type) == "array" and ($b | type) == "array" then $a + $b
            else $b end;
        if length == 2 and all(.[]; type == "object") then merge(.[0]; .[1])
        else error("settings must be two objects") end'

        # The value is JSON itself or the path of a file that holds it.
        trimmed=${theirs#"${theirs%%[![:space:]]*}"}
        if [ "${trimmed#\{}" != "$trimmed" ]; then
            merged=$(printf '%s' "$theirs" | jq -c -s "$merge" "$ours" - 2>/dev/null) || merged=
        else
            merged=$(jq -c -s "$merge" "$ours" "$theirs" 2>/dev/null) || merged=
        fi

        # No jq, or a value that did not parse: pass theirs alone and let Claude
        # say what is wrong with it.
        [ -n "$merged" ] || exec "$real" --settings "$theirs" "$@"

        exec "$real" --settings "$merged" "$@"

        """#

    static let agentHookScript = #"""
        #!/bin/sh
        # Run by Claude's hooks, with the hook's JSON on standard input. Sends the
        # pane's id and that JSON to the TTYrant that owns the pane, and prints
        # nothing: what some hooks print goes into Claude's context. With no app
        # listening it does nothing, and it never holds Claude up for long.
        #
        # With "ask" (a permission request) it stays on the line and prints what
        # the app answers, which is Claude's decision JSON, or nothing when the
        # app hangs up. Claude asks in the pane all the while.
        #
        # With "news" (in the background, after a turn) it stays on the line too.
        # What the app answers wakes Claude, which is shown it: that takes exit
        # code 2 and the words on standard error. When the app hangs up, nothing.

        [ -n "$TTYRANT_PANE_ID" ] || exit 0
        socket=$(cd "$(dirname "$0")/.." && pwd -P)/agent.sock
        [ -S "$socket" ] || exit 0
        if [ "$1" = ask ]; then
            { printf '%s\n' "$TTYRANT_PANE_ID"; cat; } | /usr/bin/nc -U "$socket" 2>/dev/null
            exit 0
        fi
        if [ "$1" = news ]; then
            [ -z "$TTYRANT_HEADLESS" ] || exit 0
            news=$({ printf '%s wait\n' "$TTYRANT_PANE_ID"; cat; } | /usr/bin/nc -U "$socket" 2>/dev/null)
            [ -n "$news" ] || exit 0
            printf '%s\n' "$news" >&2
            exit 2
        fi
        { printf '%s\n' "$TTYRANT_PANE_ID"; cat; } | /usr/bin/nc -U -w 2 "$socket" >/dev/null 2>&1
        exit 0

        """#

    static let sessionHookScript = #"""
        #!/bin/sh
        # Run by Claude's SessionStart and SessionEnd hooks, with the hook's JSON
        # on standard input. Keeps one file per pane that says which session is
        # running there, so TTYrant can resume it after a restart. It prints
        # nothing: what a SessionStart hook prints goes into Claude's context.

        # Its files are for the user alone.
        umask 077
        root=$(cd "$(dirname "$0")/.." && pwd -P)
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) hook $1 pane=${TTYRANT_PANE_ID:-none}" >>"$root/restore.log"
        [ -n "$TTYRANT_PANE_ID" ] || exit 0
        dir=$root/sessions
        file=$dir/$TTYRANT_PANE_ID.json

        case $1 in
            start)
                mkdir -p "$dir" && cat >"$file.$$" && mv -f "$file.$$" "$file"
                ;;
            end)
                cat >/dev/null
                rm -f "$file"
                ;;
        esac
        exit 0

        """#

    static let zshenv = #"""
        # TTYrant starts zsh with ZDOTDIR set to this directory, so this file
        # runs first. It gives ZDOTDIR back, runs the user's own .zshenv, and
        # loads the integration. zsh then finds every later startup file in the
        # user's directory as usual.

        if [[ -n ${TTYRANT_ORIG_ZDOTDIR+set} ]]; then
            export ZDOTDIR=$TTYRANT_ORIG_ZDOTDIR
            unset TTYRANT_ORIG_ZDOTDIR
        else
            unset ZDOTDIR
        fi

        [[ ! -r ${ZDOTDIR:-$HOME}/.zshenv ]] || builtin source "${ZDOTDIR:-$HOME}/.zshenv"

        if [[ -o interactive && -r $TTYRANT_SHELL_DIR/zsh/integration.zsh ]]; then
            builtin source "$TTYRANT_SHELL_DIR/zsh/integration.zsh"
        fi

        """#

    static let zshIntegration = #"""
        # TTYrant shell integration for zsh, loaded in interactive shells.

        [[ -n $TTYRANT_SHELL_DIR ]] || return 0
        (( ! ${+functions[_ttyrant_precmd]} )) || return 0

        builtin autoload -Uz add-zsh-hook
        builtin typeset -g _ttyrant_command_running=

        # Before each prompt.
        _ttyrant_precmd() {
            builtin local ret=$?
            builtin emulate -L zsh
            builtin setopt extended_glob no_multibyte

            # Startup files, and path_helper on a Mac, reorder PATH. Put the
            # stand-ins back in front.
            if [[ $path[1] != $TTYRANT_SHELL_DIR/bin ]]; then
                path=($TTYRANT_SHELL_DIR/bin ${path:#$TTYRANT_SHELL_DIR/bin})
            fi
            # zsh remembers where it found a command. A claude run while the
            # stand-in was deleted would hide it after the app put it back.
            # `unhash` is not enough: zsh does not look again in a folder of
            # PATH it has been through.
            if [[ -x $path[1]/claude && $commands[claude] != $path[1]/claude ]]; then
                builtin rehash
            fi

            # OSC 133 D: the command ended, with its exit status.
            if [[ -n $_ttyrant_command_running ]]; then
                builtin printf '\e]133;D;%d\a' $ret
                _ttyrant_command_running=
            fi

            # OSC 7: the directory, as a file URL.
            builtin printf '\e]7;file://%s%s\a' "$HOST" \
                "${PWD//(#m)[^A-Za-z0-9\/._~-]/%${(l:2::0:)$(( [##16] #MATCH ))}}"

            # OSC 133 A: a prompt starts.
            builtin printf '\e]133;A\a'
        }

        # After a command line is accepted, before it runs. OSC 133 C.
        _ttyrant_preexec() {
            _ttyrant_command_running=1
            builtin printf '\e]133;C\a'
        }

        add-zsh-hook precmd _ttyrant_precmd
        add-zsh-hook preexec _ttyrant_preexec

        """#

    static let bashStartup = #"""
        # TTYrant starts bash so that this file runs in place of its startup
        # files: bash 4 and later as a login shell in POSIX mode, with ENV
        # naming this file and --noprofile; bash 3.2 with this file as its
        # rcfile and TTYRANT_BASH_LOGIN set. It undoes that, runs the startup
        # files bash would have run, and loads the integration.

        if [ -n "${TTYRANT_BASH_LOGIN-}" ]; then
            builtin unset TTYRANT_BASH_LOGIN
            _ttyrant_login=1
        else
            builtin set +o posix
            # POSIX mode names another history file.
            [ "${HISTFILE-}" != "$HOME/.sh_history" ] || HISTFILE=$HOME/.bash_history
            if [ -n "${TTYRANT_ORIG_ENV+set}" ]; then
                builtin export ENV="$TTYRANT_ORIG_ENV"
                builtin unset TTYRANT_ORIG_ENV
            else
                builtin unset ENV
            fi
            _ttyrant_login=
            ! builtin shopt -q login_shell || _ttyrant_login=1
        fi

        if [ -n "$_ttyrant_login" ]; then
            builtin unset _ttyrant_login
            [ ! -r /etc/profile ] || builtin source /etc/profile
            if [ -r "$HOME/.bash_profile" ]; then
                builtin source "$HOME/.bash_profile"
            elif [ -r "$HOME/.bash_login" ]; then
                builtin source "$HOME/.bash_login"
            elif [ -r "$HOME/.profile" ]; then
                builtin source "$HOME/.profile"
            fi
        else
            builtin unset _ttyrant_login
            [ ! -r "$HOME/.bashrc" ] || builtin source "$HOME/.bashrc"
        fi

        if [[ $- == *i* && -r $TTYRANT_SHELL_DIR/bash/integration.bash ]]; then
            builtin source "$TTYRANT_SHELL_DIR/bash/integration.bash"
        fi

        """#

    static let bashIntegration = #"""
        # TTYrant shell integration for bash, loaded in interactive shells.
        # Written for bash 3.2 as well, the one macOS ships.

        [[ -n $TTYRANT_SHELL_DIR ]] || return 0
        ! builtin declare -F _ttyrant_precmd >/dev/null || return 0

        _ttyrant_running=
        _ttyrant_armed=
        _ttyrant_url_dir=
        _ttyrant_url_path=

        # Before each prompt. Runs first, so it hands the command's status on.
        _ttyrant_precmd() {
            builtin local ret=$? shims rest
            shims=$TTYRANT_SHELL_DIR/bin
            _ttyrant_armed=

            # Startup files, and path_helper on a Mac, reorder PATH. Put the
            # stand-ins back in front.
            if [[ $PATH != "$shims" && $PATH != "$shims":* ]]; then
                rest=":$PATH:"
                while [[ $rest == *":$shims:"* ]]; do rest=${rest//":$shims:"/:}; done
                rest=${rest#:}
                rest=${rest%:}
                PATH=$shims${rest:+:$rest}
            fi
            # bash remembers where it found a command. A claude run while the
            # stand-in was deleted would hide it after the app put it back.
            builtin hash -d claude 2>/dev/null

            # OSC 133 D: the command ended, with its exit status.
            if [[ -n $_ttyrant_running ]]; then
                builtin printf '\e]133;D;%d\a' "$ret"
                _ttyrant_running=
            fi

            # OSC 7: the directory, as a file URL, encoded byte by byte.
            if [[ $PWD != "$_ttyrant_url_dir" ]]; then
                # bash 3.2 splits the words of a `local` assignment.
                builtin local LC_ALL=C dir i c n hex url=
                dir=$PWD
                for (( i = 0; i < ${#dir}; i++ )); do
                    c=${dir:i:1}
                    case $c in
                        [a-zA-Z0-9/._~-]) url+=$c ;;
                        *)
                            # bash 3.2 reads the byte as signed.
                            builtin printf -v n '%d' "'$c"
                            builtin printf -v hex '%%%02X' $(( n & 255 ))
                            url+=$hex
                            ;;
                    esac
                done
                _ttyrant_url_dir=$PWD
                _ttyrant_url_path=$url
            fi
            builtin printf '\e]7;file://%s%s\a' "$HOSTNAME" "$_ttyrant_url_path"

            # OSC 133 A: a prompt starts.
            builtin printf '\e]133;A\a'
            return $ret
        }

        # Runs last before the prompt: from here the next command is the user's.
        _ttyrant_arm() {
            builtin local ret=$?
            _ttyrant_armed=1
            return $ret
        }

        # After a command line is accepted, before it runs. OSC 133 C.
        _ttyrant_preexec() {
            # An empty command line runs nothing: the next thing is our own hook.
            [[ -n $_ttyrant_armed && -z ${COMP_LINE-} && $BASH_COMMAND != _ttyrant_precmd ]] || return 0
            _ttyrant_armed=
            _ttyrant_running=1
            builtin printf '\e]133;C\a'
        }

        if [[ $(builtin declare -p PROMPT_COMMAND 2>/dev/null) == "declare -a"* ]]; then
            PROMPT_COMMAND=(_ttyrant_precmd "${PROMPT_COMMAND[@]}" _ttyrant_arm)
        else
            PROMPT_COMMAND=_ttyrant_precmd${PROMPT_COMMAND:+$'\n'$PROMPT_COMMAND}$'\n'_ttyrant_arm
        fi

        # bash 4.4 prints PS0 when a command line is accepted. The substring
        # expands to nothing and marks the command running. Older bash gets a
        # DEBUG trap, unless something else holds it.
        if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
            PS0=${PS0-}'${_ttyrant_running:0:$((_ttyrant_running=1,0))}\e]133;C\a'
        elif [[ -z $(builtin trap -p DEBUG) ]]; then
            builtin trap _ttyrant_preexec DEBUG
        fi

        """#

    static let fishIntegration = #"""
        # TTYrant shell integration for fish. TTYrant puts the directory above
        # this one's parent first on XDG_DATA_DIRS, so fish runs this file
        # before the user's config.fish. It gives XDG_DATA_DIRS back first.

        if set -q TTYRANT_ORIG_XDG_DATA_DIRS
            set -gx XDG_DATA_DIRS $TTYRANT_ORIG_XDG_DATA_DIRS
            set -e TTYRANT_ORIG_XDG_DATA_DIRS
        else
            set -e XDG_DATA_DIRS
        end

        status is-interactive; or return 0
        set -q TTYRANT_SHELL_DIR; or return 0
        functions -q __ttyrant_prompt; and return 0

        # Before each prompt. Startup files, and path_helper on a Mac, reorder
        # PATH. Put the stand-ins back in front.
        function __ttyrant_prompt --on-event fish_prompt
            set -l shims $TTYRANT_SHELL_DIR/bin
            if test "$PATH[1]" != "$shims"
                set -gx PATH $shims (string match -v -- $shims $PATH)
            end
        end

        # fish 4 sends OSC 7 and OSC 133 itself; ours would only double them.
        test (string split -f1 . -- $version) -lt 4; or return 0

        set -g __ttyrant_running

        # OSC 7: the directory, as a file URL. OSC 133 A: a prompt starts.
        function __ttyrant_report --on-event fish_prompt
            printf '\e]7;file://%s%s\a' (prompt_hostname) (string escape --style=url -- $PWD)
            printf '\e]133;A\a'
        end

        # After a command line is accepted, before it runs. OSC 133 C.
        function __ttyrant_preexec --on-event fish_preexec
            set -g __ttyrant_running 1
            printf '\e]133;C\a'
        end

        # OSC 133 D: the command ended, with its exit status.
        function __ttyrant_postexec --on-event fish_postexec
            set -l ret $status
            if test -n "$__ttyrant_running"
                printf '\e]133;D;%d\a' $ret
                set -g __ttyrant_running
            end
        end

        """#
}

/// The major version of each bash asked about, asked once.
private final class BashVersions: @unchecked Sendable {
    private let lock = NSLock()
    private var majors: [String: Int] = [:]

    func major(of shell: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if let major = majors[shell] { return major }
        let major = Self.ask(shell)
        majors[shell] = major
        return major
    }

    /// 0 when the shell would not say: the rcfile route works on every bash.
    private static func ask(_ shell: String) -> Int {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["--norc", "--noprofile", "-c", "echo ${BASH_VERSINFO[0]}"]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        guard (try? process.run()) != nil else { return 0 }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }
}
