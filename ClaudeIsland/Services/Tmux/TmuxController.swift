//
//  TmuxController.swift
//  ClaudeIsland
//
//  High-level tmux operations controller
//

import Foundation

/// Controller for tmux operations
actor TmuxController {
    static let shared = TmuxController()

    private init() {}

    func findTmuxTarget(forClaudePid pid: Int) async -> TmuxTarget? {
        await TmuxTargetFinder.shared.findTarget(forClaudePid: pid)
    }

    func findTmuxTarget(forWorkingDirectory dir: String) async -> TmuxTarget? {
        await TmuxTargetFinder.shared.findTarget(forWorkingDirectory: dir)
    }

    func sendMessage(_ message: String, to target: TmuxTarget) async -> Bool {
        await ToolApprovalHandler.shared.sendMessage(message, to: target)
    }

    func approveOnce(target: TmuxTarget) async -> Bool {
        await ToolApprovalHandler.shared.approveOnce(target: target)
    }

    func approveAlways(target: TmuxTarget) async -> Bool {
        await ToolApprovalHandler.shared.approveAlways(target: target)
    }

    func selectOption(index: Int, target: TmuxTarget) async -> Bool {
        await ToolApprovalHandler.shared.selectOption(index: index, target: target)
    }

    func submitAnswers(target: TmuxTarget) async -> Bool {
        await ToolApprovalHandler.shared.submitAnswers(target: target)
    }

    func reject(target: TmuxTarget, message: String? = nil) async -> Bool {
        await ToolApprovalHandler.shared.reject(target: target, message: message)
    }

    func switchToPane(target: TmuxTarget) async -> Bool {
        guard let tmuxPath = await TmuxPathFinder.shared.getTmuxPath() else {
            return false
        }

        do {
            _ = try await ProcessExecutor.shared.run(tmuxPath, arguments: [
                "select-window", "-t", "\(target.session):\(target.window)"
            ])

            _ = try await ProcessExecutor.shared.run(tmuxPath, arguments: [
                "select-pane", "-t", target.targetString
            ])

            // select-window/select-pane only update the target session's own
            // active window/pane; they don't move a client attached to a
            // different session. Explicitly switch any attached clients over.
            await switchAttachedClients(to: target.session, tmuxPath: tmuxPath)

            return true
        } catch {
            return false
        }
    }

    /// Move any tmux client currently attached elsewhere over to `session`,
    /// so it shows up wherever the user is already looking at tmux instead
    /// of requiring a brand new window. Returns true if a client ends up
    /// attached to `session` (whether it was already there or just moved).
    @discardableResult
    func switchAllAttachedClients(to session: String) async -> Bool {
        guard let tmuxPath = await TmuxPathFinder.shared.getTmuxPath() else { return false }
        return await switchAttachedClients(to: session, tmuxPath: tmuxPath)
    }

    @discardableResult
    private func switchAttachedClients(to session: String, tmuxPath: String) async -> Bool {
        guard let output = try? await ProcessExecutor.shared.run(tmuxPath, arguments: [
            "list-clients", "-F", "#{client_tty} #{session_name}"
        ]) else { return false }

        let lines = output.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var switchedAny = false
        for line in lines {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }

            if parts[1] == session {
                switchedAny = true
                continue
            }

            if (try? await ProcessExecutor.shared.run(tmuxPath, arguments: [
                "switch-client", "-c", parts[0], "-t", session
            ])) != nil {
                switchedAny = true
            }
        }
        return switchedAny
    }
}
