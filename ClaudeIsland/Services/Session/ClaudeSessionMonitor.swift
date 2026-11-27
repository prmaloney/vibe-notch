//
//  ClaudeSessionMonitor.swift
//  ClaudeIsland
//
//  MainActor wrapper around SessionStore for UI binding.
//  Publishes SessionState arrays for SwiftUI observation.
//

import AppKit
import Combine
import Foundation

@MainActor
class ClaudeSessionMonitor: ObservableObject {
    @Published var instances: [SessionState] = []
    @Published var pendingInstances: [SessionState] = []

    private var cancellables = Set<AnyCancellable>()

    /// Hook events must reach SessionStore in the order the socket received
    /// them. Spawning a fresh unstructured Task per event doesn't guarantee
    /// that - two Tasks racing to enter the actor can apply a later hook
    /// (e.g. a delayed PostToolUse) before an earlier one (e.g. Stop),
    /// bouncing the phase backwards and causing effects like the finish
    /// sound to fire twice for one logical turn. Feeding events through a
    /// single ordered stream, drained by one consumer, fixes that.
    /// nonisolated(unsafe): written once from the main actor in startMonitoring,
    /// then only read (yield, which is thread-safe) from HookSocketServer's
    /// @Sendable, non-actor-isolated callback.
    private nonisolated(unsafe) var hookEventContinuation: AsyncStream<HookEvent>.Continuation?

    init() {
        SessionStore.shared.sessionsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                self?.updateFromSessions(sessions)
            }
            .store(in: &cancellables)

        InterruptWatcherManager.shared.delegate = self
    }

    // MARK: - Monitoring Lifecycle

    func startMonitoring() {
        // Start periodic status rechecking
        Task {
            await SessionStore.shared.startPeriodicStatusCheck()
        }

        // Seed sessions for Claude processes that are already running but
        // idle (waiting for input) - they won't fire a hook event on their
        // own, so without this they'd stay invisible until the user's next
        // prompt.
        Task.detached(priority: .utility) {
            let discovered = SessionDiscovery.shared.discoverRunningSessions()
            for session in discovered {
                await SessionStore.shared.process(
                    .processDiscovered(sessionId: session.sessionId, cwd: session.cwd, pid: session.pid)
                )
            }
        }

        // Deployed SSH hosts talk back over their own reverse tunnel, sharing
        // the same fixed socket path HookSocketServer listens on below - no
        // separate ingestion path needed for their hook events.
        SSHHostManager.shared.startAllDeployedTunnels()

        let (stream, continuation) = AsyncStream<HookEvent>.makeStream()
        hookEventContinuation = continuation
        Task {
            for await event in stream {
                await SessionStore.shared.process(.hookReceived(event))
            }
        }

        HookSocketServer.shared.start(
            onEvent: { [weak self] event in
                self?.hookEventContinuation?.yield(event)

                if event.sessionPhase == .processing {
                    Task { @MainActor in
                        InterruptWatcherManager.shared.startWatching(
                            sessionId: event.sessionId,
                            cwd: event.cwd
                        )
                    }
                }

                if event.status == "ended" {
                    Task { @MainActor in
                        InterruptWatcherManager.shared.stopWatching(sessionId: event.sessionId)
                    }
                }

                if event.event == "Stop" {
                    HookSocketServer.shared.cancelPendingPermissions(sessionId: event.sessionId)
                }

                if event.event == "PostToolUse", let toolUseId = event.toolUseId {
                    HookSocketServer.shared.cancelPendingPermission(toolUseId: toolUseId)
                }
            },
            onPermissionFailure: { sessionId, toolUseId in
                Task {
                    await SessionStore.shared.process(
                        .permissionSocketFailed(sessionId: sessionId, toolUseId: toolUseId)
                    )
                }
            }
        )
    }

    func stopMonitoring() {
        HookSocketServer.shared.stop()
        Task {
            await SessionStore.shared.stopPeriodicStatusCheck()
        }
    }

    // MARK: - Permission Handling

    func approvePermission(sessionId: String) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId),
                  let permission = session.activePermission else {
                return
            }

            HookSocketServer.shared.respondToPermission(
                toolUseId: permission.toolUseId,
                decision: "allow"
            )

            await SessionStore.shared.process(
                .permissionApproved(sessionId: sessionId, toolUseId: permission.toolUseId)
            )
        }
    }

    func denyPermission(sessionId: String, reason: String?) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId),
                  let permission = session.activePermission else {
                return
            }

            HookSocketServer.shared.respondToPermission(
                toolUseId: permission.toolUseId,
                decision: "deny",
                reason: reason
            )

            await SessionStore.shared.process(
                .permissionDenied(sessionId: sessionId, toolUseId: permission.toolUseId, reason: reason)
            )
        }
    }

    /// Answer one question of a pending `AskUserQuestion` by typing the chosen
    /// option into the session's tmux pane. If there's a real pending
    /// permission (non-auto-mode configurations), the first answer also
    /// releases it - nothing runs, and no picker renders, until then. In
    /// auto-approval configurations there's no permission to release at all:
    /// the tool is already running and its picker is already on screen, so
    /// we just type straight into it.
    func answerQuestion(sessionId: String, questionIndex: Int, optionIndex: Int) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId),
                  session.isInTmux, session.host == nil, let pid = session.pid,
                  session.interactiveQuestionContext != nil else {
                return
            }
            guard let target = await TmuxController.shared.findTmuxTarget(forClaudePid: pid) else {
                return
            }

            if questionIndex == 0 {
                if let permission = session.activePermission {
                    HookSocketServer.shared.respondToPermission(
                        toolUseId: permission.toolUseId,
                        decision: "allow"
                    )
                    await SessionStore.shared.process(
                        .permissionApproved(sessionId: sessionId, toolUseId: permission.toolUseId)
                    )
                    // Give the CLI a moment to actually run the tool and render its picker.
                    try? await Task.sleep(for: .milliseconds(400))
                }
                // Auto-mode: the picker is already showing, nothing to release.
            } else {
                // Gap between successive answers so the picker has time to advance.
                try? await Task.sleep(for: .milliseconds(200))
            }

            _ = await TmuxController.shared.selectOption(index: optionIndex, target: target)
        }
    }

    /// Confirm the "Submit answers" screen that appears once every question
    /// in an AskUserQuestion has been answered.
    func submitQuestionAnswers(sessionId: String) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId),
                  session.isInTmux, session.host == nil, let pid = session.pid else {
                return
            }
            guard let target = await TmuxController.shared.findTmuxTarget(forClaudePid: pid) else {
                return
            }
            _ = await TmuxController.shared.submitAnswers(target: target)
        }
    }

    /// Rename a local tmux session by sending Claude Code's own `/rename` slash command.
    func renameSession(sessionId: String, newTitle: String) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId),
                  session.isInTmux, let pid = session.pid else {
                return
            }
            guard let target = await TmuxController.shared.findTmuxTarget(forClaudePid: pid) else {
                return
            }
            await SessionStore.shared.process(.titleRenamedOptimistically(sessionId: sessionId, title: newTitle))
            _ = await TmuxController.shared.sendMessage("/rename \(newTitle)", to: target)
        }
    }

    /// Archive (remove) a session from the instances list
    func archiveSession(sessionId: String) {
        Task {
            await SessionStore.shared.process(.sessionEnded(sessionId: sessionId))
        }
    }

    // MARK: - State Update

    private func updateFromSessions(_ sessions: [SessionState]) {
        instances = sessions
        pendingInstances = sessions.filter { $0.needsAttention }
    }

    // MARK: - History Loading (for UI)

    /// Request history load for a session
    func loadHistory(sessionId: String, cwd: String) {
        Task {
            await SessionStore.shared.process(.loadHistory(sessionId: sessionId, cwd: cwd))
        }
    }
}

// MARK: - Interrupt Watcher Delegate

extension ClaudeSessionMonitor: JSONLInterruptWatcherDelegate {
    nonisolated func didDetectInterrupt(sessionId: String) {
        Task {
            await SessionStore.shared.process(.interruptDetected(sessionId: sessionId))
        }

        Task { @MainActor in
            InterruptWatcherManager.shared.stopWatching(sessionId: sessionId)
        }
    }
}
