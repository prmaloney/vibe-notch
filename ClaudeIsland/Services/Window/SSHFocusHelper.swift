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

        return openNewConnection(host: sshHost, session: session)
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
    /// and attaches (or creates) the right tmux session. Delivered as a
    /// generated `.command` file opened via `open`, so it launches whatever
    /// the user's default terminal app is rather than hardcoding one.
    private func openNewConnection(host: SSHHost, session: SessionState) -> Bool {
        let sessionName = tmuxSessionName(for: session) ?? session.sessionId
        let script = "#!/bin/sh\nssh -t \(shellQuote(host.target)) tmux new-session -A -t \(shellQuote(sessionName))\n"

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
