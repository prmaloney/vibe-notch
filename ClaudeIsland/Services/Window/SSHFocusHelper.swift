//
//  SSHFocusHelper.swift
//  ClaudeIsland
//
//  Focus/connect handling for remote (SSH host) sessions - the counterpart
//  to TerminalFocusController for local sessions. There's no local pid tree
//  entry for a remote Claude process, so the only thing we can ever match
//  against locally is an already-open `ssh` client whose own argv embeds
//  the target host and tmux session (which is true of any connection this
//  app opens itself, see `openNewConnection`). No pane-level precision -
//  window-level focus, or a brand new window if nothing matches.
//

import AppKit
import Foundation
import os.log

private let logger = Logger(subsystem: "com.claudeisland", category: "SSHFocus")

actor SSHFocusHelper {
    static let shared = SSHFocusHelper()

    private init() {}

    func focusOrConnect(session: SessionState) async -> Bool {
        guard let hostId = session.host else { return false }

        let hosts = await SSHHostStore.shared.hosts
        guard let sshHost = hosts.first(where: { $0.hostId == hostId }) else {
            logger.error("No configured SSH host matches hostId \(hostId, privacy: .public)")
            return false
        }

        if let terminalPid = await findLocalTerminalPid(forHost: sshHost, session: session) {
            return await activateApp(pid: terminalPid)
        }

        return await openNewConnection(host: sshHost, session: session)
    }

    // MARK: - Match an already-open connection

    private func findLocalTerminalPid(forHost host: SSHHost, session: SessionState) async -> Int? {
        let tree = ProcessTreeBuilder.shared.buildTree()
        let tmuxSessionName = tmuxSessionName(for: session)

        for (pid, info) in tree where info.command.lowercased().contains("ssh") {
            guard let args = fullCommandLine(pid: pid), args.contains(host.target) else { continue }
            if let tmuxSessionName, !args.contains(tmuxSessionName) { continue }

            // An ssh connection opened inside a LOCAL tmux pane has no
            // terminal ancestor of its own - its ancestry dead-ends at the
            // tmux server, not a terminal window (same reason
            // TerminalFocusController doesn't just walk ancestry for
            // in-tmux local Claude sessions either). Find it via whichever
            // terminal currently has a client attached to that local
            // session instead, switching the client onto the right pane
            // first in case it's attached elsewhere.
            if ProcessTreeBuilder.shared.isInTmux(pid: pid, tree: tree),
               let localTarget = await TmuxController.shared.findTmuxTarget(forClaudePid: pid) {
                _ = await TmuxController.shared.switchToPane(target: localTarget)
                if let terminalPid = await TerminalFocusController.shared.tmuxClientTerminalPid(
                    forSession: localTarget.session, tree: tree
                ) {
                    return terminalPid
                }
            }

            if let terminalPid = ProcessTreeBuilder.shared.findTerminalPid(forProcess: pid, tree: tree) {
                return terminalPid
            }
        }
        return nil
    }

    private nonisolated func fullCommandLine(pid: Int) -> String? {
        ProcessExecutor.shared.runSyncOrNil("/bin/ps", arguments: ["-p", String(pid), "-o", "command="])
    }

    // MARK: - Open a new connection

    /// No match found locally - open a fresh terminal window that SSHes in
    /// and attaches (or creates) the right tmux session. By default this is
    /// delivered as a generated `.command` file opened via `open`, so it
    /// launches whatever the user's default terminal app is rather than
    /// hardcoding one - unless the user has picked a specific app in
    /// Settings (e.g. Ghostty), in which case we launch it directly and, if
    /// tmux is available locally, wrap the connection in a local tmux
    /// session too (see `openViaLocalTmux`).
    private func openNewConnection(host: SSHHost, session: SessionState) async -> Bool {
        let sessionName = tmuxSessionName(for: session) ?? session.sessionId
        let sshCommand = "ssh -t \(shellQuote(host.target)) tmux new-session -A -t \(shellQuote(sessionName))"

        guard let bundleId = AppSettings.preferredTerminal.bundleIdentifier,
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else {
            return openViaCommandFile(sshCommand: sshCommand)
        }

        if let tmuxPath = await TmuxPathFinder.shared.getTmuxPath() {
            return await openViaLocalTmux(
                appURL: appURL, tmuxPath: tmuxPath, host: host,
                sshCommand: sshCommand, remoteSessionName: sessionName
            )
        }

        return await openViaApp(at: appURL, sshCommand: sshCommand)
    }

    /// Wraps the ssh connection in a new local tmux session - local tmux =>
    /// ssh => remote tmux => claude - so it's resilient to the terminal
    /// window itself closing, and can be reattached the same way any other
    /// local tmux session would be. If a tmux client is already attached
    /// somewhere locally (e.g. the user's current terminal window), that
    /// client is switched onto the new session in place, exactly as if the
    /// user had typed `tmux new-session` themselves - no extra window opens.
    /// Only if nothing is attached locally do we fall back to opening the
    /// preferred app in a fresh window attached to the new session.
    private func openViaLocalTmux(
        appURL: URL, tmuxPath: String, host: SSHHost, sshCommand: String, remoteSessionName: String
    ) async -> Bool {
        let localName = localTmuxSessionName(host: host, remoteSessionName: remoteSessionName)

        let alreadyExists = (try? await ProcessExecutor.shared.run(tmuxPath, arguments: [
            "has-session", "-t", localName
        ])) != nil

        if !alreadyExists {
            do {
                _ = try await ProcessExecutor.shared.run(tmuxPath, arguments: [
                    "new-session", "-d", "-s", localName, "TERM=xterm-256color \(sshCommand); exec $SHELL -l"
                ])
            } catch {
                logger.error("Failed to create local tmux session: \(error.localizedDescription, privacy: .public)")
                return await openViaApp(at: appURL, sshCommand: sshCommand)
            }
        }

        if await TmuxController.shared.switchAllAttachedClients(to: localName) {
            let tree = ProcessTreeBuilder.shared.buildTree()
            if let terminalPid = await TerminalFocusController.shared.tmuxClientTerminalPid(forSession: localName, tree: tree) {
                return await activateApp(pid: terminalPid)
            }
        }

        // Nothing attached locally to hand off to - open a fresh window
        // attached directly to the session we just created.
        return await openViaApp(at: appURL, sshCommand: "\(tmuxPath) attach -t \(shellQuote(localName))")
    }

    private func localTmuxSessionName(host: SSHHost, remoteSessionName: String) -> String {
        let raw = "claude-island-\(host.target)-\(remoteSessionName)"
        return String(raw.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" })
    }

    /// Launches a specific terminal app directly, passing it the command to
    /// run via `-e` (the convention shared by Ghostty and most other
    /// terminal emulators). Unlike a `.command` file opened in the user's
    /// default terminal (which stays open on shell exit per that app's own
    /// prefs), a directly-launched `-e` command's window closes the instant
    /// the command exits - so if ssh fails or the connection drops, the
    /// window just flashes shut. Drop into a login shell afterward so the
    /// window stays put and any error is actually visible.
    private func openViaApp(at appURL: URL, sshCommand: String) async -> Bool {
        // ssh requests a pty using the local TERM. Ghostty's own TERM
        // (xterm-ghostty) usually isn't in the remote host's terminfo db,
        // which makes ssh reject the pty outright - override it with a
        // value every remote is guaranteed to know.
        let command = "TERM=xterm-256color \(sshCommand); exec $SHELL -l"

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["-e", "/bin/sh", "-c", command]
        configuration.createsNewApplicationInstance = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
            return true
        } catch {
            logger.error("Failed to launch \(appURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return openViaCommandFile(sshCommand: sshCommand)
        }
    }

    private func openViaCommandFile(sshCommand: String) -> Bool {
        let script = "#!/bin/sh\n\(sshCommand)\n"

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-island-connect-\(UUID().uuidString).command")

        do {
            try script.write(to: tempURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempURL.path)
        } catch {
            logger.error("Failed to write connect script: \(error.localizedDescription, privacy: .public)")
            return false
        }

        return NSWorkspace.shared.open(tempURL)
    }

    private func tmuxSessionName(for session: SessionState) -> String? {
        guard let target = session.remoteTmuxTarget else { return nil }
        return target.split(separator: ":").first.map(String.init)
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - App activation

    @MainActor
    private func activateApp(pid: Int) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid_t(pid)) else {
            return false
        }
        return app.activate(options: [.activateAllWindows])
    }
}
