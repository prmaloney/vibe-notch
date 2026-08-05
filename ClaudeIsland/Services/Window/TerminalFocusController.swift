//
//  TerminalFocusController.swift
//  ClaudeIsland
//
//  Focuses a Claude session's terminal without depending on yabai.
//
//  The focus flow has two independent layers:
//    1. Switch the tmux session/window/pane so the right pane is active.
//       This is pure tmux (`select-window` + `select-pane`), no yabai.
//    2. Raise the terminal GUI window. Instead of yabai's window manager,
//       we find the terminal app's PID by walking the process tree from the
//       tmux client (or the Claude process itself for non-tmux sessions) and
//       bring it to the front with `NSRunningApplication.activate()`.
//
//  This works for any terminal in `TerminalAppRegistry` and needs no external
//  tools. It cannot switch macOS Spaces or raise a specific window among many
//  in the same app (yabai could), but it reliably activates the terminal app.
//

import AppKit
import Foundation
import os.log

private let logger = Logger(subsystem: "com.claudeisland", category: "TerminalFocus")

actor TerminalFocusController {
    static let shared = TerminalFocusController()

    private init() {}

    /// Focus the terminal for a Claude session. Returns true if we activated a
    /// terminal app (tmux pane switching is best-effort and doesn't gate this).
    func focus(session: SessionState) async -> Bool {
        if session.host != nil {
            return await SSHFocusHelper.shared.focusOrConnect(session: session)
        }

        logger.notice("focus start: sessionId=\(session.sessionId, privacy: .public) pid=\(session.pid ?? -1) isInTmux=\(session.isInTmux) cwd=\(session.cwd, privacy: .public)")
        let tree = ProcessTreeBuilder.shared.buildTree()

        // 1. Switch tmux to the right pane (best effort; only relevant in tmux).
        let target = await resolveTmuxTarget(for: session)
        logger.notice("resolved tmux target: \(target?.targetString ?? "nil", privacy: .public)")
        if let target {
            let switched = await TmuxController.shared.switchToPane(target: target)
            logger.notice("switchToPane -> \(switched)")
        }

        // 2. Find the terminal app PID and bring it to the front.
        guard let terminalPid = await terminalPid(for: session, target: target, tree: tree) else {
            logger.error("no terminal PID found; focus aborted")
            return false
        }
        logger.notice("terminal PID = \(terminalPid)")

        let activated = await activateApp(pid: terminalPid)
        logger.notice("activateApp(\(terminalPid)) -> \(activated)")
        return activated
    }

    // MARK: - Tmux target resolution

    private func resolveTmuxTarget(for session: SessionState) async -> TmuxTarget? {
        guard session.isInTmux else { return nil }

        if let pid = session.pid,
           let target = await TmuxController.shared.findTmuxTarget(forClaudePid: pid) {
            return target
        }
        return await TmuxController.shared.findTmuxTarget(forWorkingDirectory: session.cwd)
    }

    // MARK: - Terminal PID resolution

    private func terminalPid(
        for session: SessionState,
        target: TmuxTarget?,
        tree: [Int: ProcessInfo]
    ) async -> Int? {
        // Preferred: the terminal hosting the tmux client attached to this session.
        if let target,
           let clientTerminal = await tmuxClientTerminalPid(forSession: target.session, tree: tree) {
            return clientTerminal
        }

        // Fallback (non-tmux, or no attached client found): walk up from the
        // Claude process to its terminal ancestor.
        if let pid = session.pid,
           let terminal = ProcessTreeBuilder.shared.findTerminalPid(forProcess: pid, tree: tree) {
            return terminal
        }

        return nil
    }

    /// Find the terminal app PID hosting a tmux client attached to `session`.
    /// Not private - SSHFocusHelper reuses this for the same reason it exists
    /// here: an ssh connection running inside a LOCAL tmux pane has no
    /// terminal ancestor of its own (the pane's ancestry dead-ends at the
    /// tmux server), so the only way to find the right window is via
    /// whichever terminal currently has a client attached to that session.
    func tmuxClientTerminalPid(forSession session: String, tree: [Int: ProcessInfo]) async -> Int? {
        guard let tmuxPath = await TmuxPathFinder.shared.getTmuxPath() else { return nil }

        do {
            let output = try await ProcessExecutor.shared.run(tmuxPath, arguments: [
                "list-clients", "-t", session, "-F", "#{client_pid}"
            ])

            let clientPids = output.components(separatedBy: "\n")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }

            for clientPid in clientPids {
                if let terminal = ProcessTreeBuilder.shared.findTerminalPid(forProcess: clientPid, tree: tree) {
                    return terminal
                }
            }
        } catch {
            return nil
        }

        return nil
    }

    // MARK: - App activation

    /// `NSRunningApplication.activate()` only requests activation - it
    /// returns before the window server actually hands over key/active
    /// status, so a single fire-and-forget call can lose a race against our
    /// own (nonactivating) panel reclaiming focus. Verify and retry briefly.
    private func activateApp(pid: Int) async -> Bool {
        guard let app = await MainActor.run(body: { NSRunningApplication(processIdentifier: pid_t(pid)) }) else {
            return false
        }

        for attempt in 0..<3 {
            let requested = await MainActor.run { app.activate(options: [.activateAllWindows]) }
            if !requested { return false }

            try? await Task.sleep(for: .milliseconds(80))
            if await MainActor.run(body: { app.isActive }) {
                return true
            }
            logger.notice("activation attempt \(attempt) didn't stick, retrying")
        }

        return await MainActor.run(body: { app.isActive })
    }
}
