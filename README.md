# TTYrant

A native macOS terminal built around AI coding agents.

TTYrant is a terminal first: tabs, splits and a shell that behaves the way you
expect. Around it sit docks that know what your agents are doing. Every pane
runs `claude` through TTYrant's hooks, so each Claude Code session shows up in
the Agents panel with its state, current tool, pending permission requests,
context usage, branch and worktree, whether you started it from the app or typed
it by hand.

It is written in Swift with AppKit, and it runs only on macOS.

> TTYrant is early software, built for its author's daily use first. Expect
> rough edges and changes between releases.

## Features

- **Agents panel.** A live list of Claude Code sessions across every window and
  tab. Click one to bring its pane forward. Allow or deny a permission request
  in one click, and jump to the next agent that needs you. Group the list by
  workspace, click a workspace to fold its agents away, and drag an agent to
  move its tab. If you turn it on in Settings,
  an idle session is told when a pull request it opened is merged, closed, fails
  its checks or leaves the merge queue.
- **Pull requests.** An agent lists the pull requests it opened and those of the
  branches it works on, with their state, checks, review and place in the merge
  queue. Sign in with GitHub in Settings, under Accounts. If you would rather not,
  TTYrant uses the sign-in of the GitHub CLI (`gh`), when it is there.
- **Tickets.** An agent lists the GitHub issues and Jira Cloud tickets it works on,
  found by its branch and the titles of its pull requests, or pasted by you. Those
  you only mention in a prompt are kept apart. Click one to read its description and
  comments in the Tickets panel. For a GitHub issue you can change its status and add
  a comment there too. A plugin does this for each platform, so others can follow.
  Jira takes an API token, on the Accounts page in Settings.
- **Search.** Cmd-P finds an agent, a past Claude session or a tab in any window:
  by pull request number, URL or title, by ticket, by name or branch, or by what was
  asked, said and changed. Return goes to it, or resumes a session that has
  ended. It also finds saved connections, and the databases, schemas, tables, views and
  functions the Connections panel has read, and shows them there. Last come
  matches in the output of every open terminal: Return selects one where it is.
- **Tabs, splits and docks.** Its own tab bar, with drag to reorder and tear-off
  to a new window. Each tab is a tree of split panes. Docks on the left, right
  and bottom hold panels and stay put when you switch tabs. The Tools menu turns
  off the panels you don't use.
- **Macros.** Write a bash script or a query with the arguments it takes, then run it from
  the Macros panel or Cmd-P: a dialog asks for the values, shows the script or the
  query, and runs it in a new tab or leaves it there for you to run.
- **Git panel.** Changes in the active pane's working tree, or in the agent's
  worktree. Diffs, stage and unstage, commit, fetch and push.
- **Postgres and MySQL query tabs.** Saved connections, a schema tree, queries
  saved per database as plain `.sql` files, SQL highlighting, a result grid, and
  export to CSV, JSON, Excel or
  SQL INSERT statements, or a whole table with its structure. Create and change tables, with their indexes, foreign
  keys, unique and check constraints, triggers, comment and options, in a
  designer tab that shows its SQL before it runs. Vacuum, analyze, reindex, optimize or check a table, as its
  server can, and read what the server says. Create and edit functions and procedures
  the same way, call them from a query tab filled in for you, or drop them. Create, edit, refresh and drop views. MySQL tabs reach MariaDB servers too. A connection can go
  through an SSH tunnel, opened with your own `ssh` and its config.
- **Right-click.** Open or copy the link or file under the pointer, write to an email
  address or add it to your contacts, open the man page of a selected command, search
  the web for a selection, copy all a command printed, or split the pane.
  In a program that takes the mouse, hold Option to give it the click instead.
- **Links.** `ttyrant://` links open things from a note, a script or a bookmarklet;
  see [Links](#links).
- **Plain-text config.** Settings, keybindings and themes live in
  `~/.config/ttyrant` and apply live when the files change, with no restart.
  The settings window edits the same files.
- **Themes.** Light and dark themes that can follow the system appearance. Imports
  color themes from VS Code (`.json`, `.vsix`) and iTerm2 (`.itermcolors`).
- **Updates.** Checks for new releases and installs them (via Sparkle).

## Links

| Link | Opens |
|---|---|
| `ttyrant://pr?url=https://github.com/owner/name/pull/12` | The agent that opened that pull request, or a search for it |
| `ttyrant://ticket?key=owner/name%2349` | The agent that works on that ticket, or a search for it, which lists past sessions too |
| `ttyrant://session/<id>` | The agent with that Claude session, resumed in a new tab when it is not open |
| `ttyrant://open?path=/some/folder` | A new tab in that folder, after asking |
| `ttyrant://settings/git` | That page of Settings |
| `ttyrant://command?c=ls%20-al&d=/some/folder` | A new tab with that command, after asking; without `d`, in your home folder |

Percent-encode the values, a `#` and a `&` above all; a `+` stays a plus. A folder is
a full path on this Mac and can start with `~/`. Any web page can open such a link, so
a command with a line break or an invisible character is refused, and nothing runs
before you say so.

## Install

Download the disk image for your Mac's chip (Apple silicon or Intel) from
[Releases](https://github.com/ratchet-relay/ttyrant/releases) and drag TTYrant to
Applications. Requires macOS 14 or later.

If a release says it is unsigned, macOS refuses to open it the first time. Go to
System Settings, Privacy & Security, and click "Open Anyway", or run:

```sh
xattr -dr com.apple.quarantine /Applications/TTYrant.app
```

## Claude Code versions

TTYrant follows your Claude Code sessions through Claude Code's hooks, so the
Agents panel, permission prompts and bringing sessions back depend on them.
Claude Code 2.1.89 or later is required: older versions do not accept TTYrant's
hooks. 2.1.335 or later is recommended. Before that, an interrupted turn may not
show as interrupted right away.

Claude Code updates often, and a new version can change how these features
behave. If something breaks, tell us which version you have
(`claude --version`).

## Build from source

You need Xcode 27.3 or later (CI pins 27.3).

```sh
swift build                  # build the package
swift test                   # run the tests
swift run TTYrantDev         # run a development build
Tools/install.sh             # build the Release app and install it to /Applications
```

A development build keeps its state in `~/.local/share/ttyrant-dev`, apart from
the installed app's `~/.local/share/ttyrant`, so both can run at once. They share
`~/.config/ttyrant`, but not the passwords of saved database connections or the
secrets of plugins: enter those again in a development build.

`Tools/install.sh` replaces `/Applications/TTYrant.app`, so quit TTYrant first
and run the script from another terminal.

It gives the build the version `X.Y.999`, from the latest `vX.Y.0` tag (run
`git fetch --tags` first). The app then updates itself to the next minor version,
but not to a patch of the one before, which is behind `main`.

### Layout

| Path | What it holds |
|---|---|
| `Sources/TTYrantKit` | Models with no AppKit: config, layout, agents |
| `Sources/TerminalEngine` | The PTY and the engine protocol |
| `Sources/SwiftTermEngine` | The engine, built on a vendored SwiftTerm |
| `Sources/DatabaseDriver`, `Sources/PostgresDriver`, `Sources/MySQLDriver` | Database access; Postgres via a static libpq, MySQL and MariaDB via a static MariaDB Connector/C |
| `Sources/PluginKit`, `Sources/PluginHost` | The messages between the app and a plugin; starting, asking and stopping plugins |
| `Sources/GitHubAPI` | Asks GitHub's API, for pull requests and the GitHub Integration plugin |
| `Sources/SettingFields` | The fields a database connection and a plugin's settings are drawn from |
| `Plugins` | The plugins that come with the app, each a program of its own |
| `Sources/TTYrantUI` | Windows, panes, docks, panels, settings |
| `App` | The app's entry point |
| `Vendor` | SwiftTerm (patched, see `Vendor/SwiftTerm/VENDORED.md`) and the OpenSSL, libpq and Connector/C builds |
| `Tools` | Install, release, icon and client library build scripts |

## Extensions

Extensions are separate programs. They talk to TTYrant over a local socket and
never run inside the app. An extension that only talks to TTYrant this way is
not a derivative work of TTYrant, and you can license it however you like.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). To report a security problem, see
[SECURITY.md](SECURITY.md); please don't open a public issue for it.

## License

Copyright (C) 2026 Will Fitch.

TTYrant is free software: you can redistribute it and modify it under the terms
of the GNU General Public License, version 3 only, as published by the Free
Software Foundation. See [LICENSE](LICENSE).

Using TTYrant puts you under no obligation, for yourself or across a company. The
GPL's conditions apply only when you distribute TTYrant or a modified version:
whoever receives it must also get its full source under the same license.

**Additional term under section 7(e) of the GPL:** this license grants no rights
to the TTYrant name, logo or icon. A modified version must not use them as its
own name or branding. See [TRADEMARKS.md](TRADEMARKS.md).

TTYrant includes third-party software under its own licenses. See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
