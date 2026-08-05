//
//  SSHHostManager.swift
//  ClaudeIsland
//
//  Deploys the remote hook script to a configured SSH host, keeps a
//  persistent reverse tunnel open so its events reach HookSocketServer, and
//  runs the initial --discover scan for already-running sessions.
//

import Combine
import Foundation
import os.log

private let logger = Logger(subsystem: "com.claudeisland", category: "SSHHostManager")

enum DeployState: Equatable {
    case idle
    case deploying(String)
    case success
    case failure(String)
}

@MainActor
class SSHHostManager: ObservableObject {
    static let shared = SSHHostManager()

    @Published private(set) var deployStates: [UUID: DeployState] = [:]

    private var tunnelProcesses: [UUID: Process] = [:]
    private var tunnelBackoff: [UUID: TimeInterval] = [:]
    private var stoppedIntentionally: Set<UUID> = []
    private var livenessCheckTask: Task<Void, Never>?

    /// The hook stream only reports a remote session ending gracefully
    /// (Stop/SubagentStop). A `kill -9` on the remote box sends nothing, so
    /// without a periodic --discover sweep a dead remote session stays
    /// "processing" forever - which also hides its trash icon in the UI.
    private let livenessCheckIntervalSeconds: UInt64 = 20

    private init() {}

    // MARK: - Deploy

    func deploy(host: SSHHost) async {
        deployStates[host.id] = .deploying("Preparing script")

        guard let localScript = writeTemplatedScript(hostId: host.hostId) else {
            deployStates[host.id] = .failure("Bundled hook script not found")
            return
        }
        defer { try? FileManager.default.removeItem(at: localScript) }

        deployStates[host.id] = .deploying("Checking remote python3")
        let pythonCheck = await ProcessExecutor.shared.runWithResult(
            "/usr/bin/ssh", arguments: [host.target, "which", "python3"]
        )
        guard case .success = pythonCheck else {
            deployStates[host.id] = .failure("python3 not found on \(host.target)")
            return
        }

        deployStates[host.id] = .deploying("Copying hook script")
        let mkdirResult = await ProcessExecutor.shared.runWithResult(
            "/usr/bin/ssh", arguments: [host.target, "mkdir -p ~/.claude-island"]
        )
        guard case .success = mkdirResult else {
            deployStates[host.id] = .failure("Could not create ~/.claude-island on \(host.target)")
            return
        }

        let scpResult = await ProcessExecutor.shared.runWithResult(
            "/usr/bin/scp", arguments: [localScript.path, "\(host.target):.claude-island/hook.py"]
        )
        guard case .success = scpResult else {
            deployStates[host.id] = .failure("Failed to copy hook script to \(host.target)")
            return
        }

        deployStates[host.id] = .deploying("Installing hooks")
        let installResult = await ProcessExecutor.shared.runWithResult(
            "/usr/bin/ssh",
            arguments: [host.target, "chmod +x ~/.claude-island/hook.py && python3 ~/.claude-island/hook.py --install-hooks"]
        )
        guard case .success = installResult else {
            deployStates[host.id] = .failure("Installing hooks on \(host.target) failed")
            return
        }

        deployStates[host.id] = .deploying("Opening tunnel")
        startTunnel(for: host)

        deployStates[host.id] = .deploying("Scanning for existing sessions")
        await runDiscover(for: host)

        SSHHostStore.shared.markDeployed(id: host.id, at: Date())
        deployStates[host.id] = .success
        startLivenessChecks()
    }

    private func writeTemplatedScript(hostId: String) -> URL? {
        guard let bundled = Bundle.main.url(forResource: "claude-island-remote-hook", withExtension: "py"),
              let template = try? String(contentsOf: bundled, encoding: .utf8) else {
            return nil
        }

        let customized = template.replacingOccurrences(of: "__HOST_ID__", with: hostId)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-island-remote-hook-\(UUID().uuidString).py")

        guard (try? customized.write(to: tempURL, atomically: true, encoding: .utf8)) != nil else {
            return nil
        }
        return tempURL
    }

    // MARK: - Discovery

    /// Run --discover on an already-deployed host and seed any sessions found.
    /// Called once at the end of `deploy`, and again for every deployed host
    /// at app launch (see `startAllDeployedTunnels`) to pick up sessions that
    /// were already running before this app instance started.
    func runDiscover(for host: SSHHost) async {
        let result = await ProcessExecutor.shared.runWithResult(
            "/usr/bin/ssh", arguments: [host.target, "python3 ~/.claude-island/hook.py --discover"]
        )
        guard case .success(let processResult) = result,
              let data = processResult.output.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            logger.warning("--discover on \(host.target, privacy: .public) produced no usable output")
            return
        }

        let sessions: [DiscoveredRemoteSession] = raw.compactMap { entry in
            guard let sessionId = entry["session_id"] as? String,
                  let cwd = entry["cwd"] as? String,
                  let pid = entry["pid"] as? Int else { return nil }
            return DiscoveredRemoteSession(
                sessionId: sessionId,
                cwd: cwd,
                pid: pid,
                tmuxTarget: entry["tmux_target"] as? String,
                customTitle: entry["custom_title"] as? String,
                lastMessage: entry["last_message"] as? String,
                lastMessageRole: entry["last_message_role"] as? String,
                model: entry["model"] as? String
            )
        }

        // The raw scan is every `claude` process currently alive on the
        // host, independent of whether we already track a session for it -
        // reuse it to end any tracked session whose pid has since died
        // (e.g. `kill -9`, dropped VM) without a graceful Stop hook.
        let livePids = Set(raw.compactMap { $0["pid"] as? Int })
        await SessionStore.shared.process(.remoteLivenessChecked(hostId: host.hostId, livePids: livePids))

        guard !sessions.isEmpty else { return }
        await SessionStore.shared.process(.remoteSessionsDiscovered(hostId: host.hostId, sessions: sessions))
    }

    // MARK: - Tunnel Lifecycle

    /// Start (or restart) all deployed hosts' tunnels. Call once at app launch.
    func startAllDeployedTunnels() {
        for host in SSHHostStore.shared.hosts where host.deployedAt != nil {
            startTunnel(for: host)
            Task { await runDiscover(for: host) }
        }
        startLivenessChecks()
    }

    /// Periodically re-run --discover on every deployed host so a remote
    /// session whose process died without a graceful hook (killed, host
    /// rebooted, etc.) still gets ended here.
    private func startLivenessChecks() {
        guard livenessCheckTask == nil else { return }
        let intervalSeconds = livenessCheckIntervalSeconds
        livenessCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalSeconds * 1_000_000_000)
                guard !Task.isCancelled, let self else { break }
                for host in SSHHostStore.shared.hosts where host.deployedAt != nil {
                    await self.runDiscover(for: host)
                }
            }
        }
    }

    func startTunnel(for host: SSHHost) {
        stoppedIntentionally.remove(host.id)
        launchTunnelProcess(for: host)
    }

    func stopTunnel(for hostId: UUID) {
        stoppedIntentionally.insert(hostId)
        tunnelProcesses[hostId]?.terminate()
        tunnelProcesses.removeValue(forKey: hostId)
        tunnelBackoff.removeValue(forKey: hostId)
    }

    private func launchTunnelProcess(for host: SSHHost) {
        Task {
            // A prior tunnel that dropped uncleanly (network change, sleep,
            // SSH client killed) can leave a stale remote socket file behind.
            // sshd refuses to bind a new -R forward over it and exits
            // immediately (ExitOnForwardFailure=yes), so without this the
            // reconnect loop above retries forever and never succeeds.
            // StreamLocalBindUnlink is a server-side sshd_config setting
            // (not something the client can request for -R forwards), so
            // clearing the file ourselves first is the only reliable fix.
            _ = await ProcessExecutor.shared.runWithResult(
                "/usr/bin/ssh", arguments: [host.target, "rm -f /tmp/claude-island.sock"]
            )
            await MainActor.run {
                self.launchTunnelProcessNow(for: host)
            }
        }
    }

    private func launchTunnelProcessNow(for host: SSHHost) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-N",
            "-R", "/tmp/claude-island.sock:/tmp/claude-island.sock",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            host.target,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.handleTunnelExit(for: host)
            }
        }

        do {
            try process.run()
            tunnelProcesses[host.id] = process
            tunnelBackoff[host.id] = 1
            logger.info("Tunnel opened for \(host.target, privacy: .public)")
        } catch {
            logger.error("Failed to launch tunnel for \(host.target, privacy: .public): \(error.localizedDescription, privacy: .public)")
            scheduleReconnect(for: host)
        }
    }

    private func handleTunnelExit(for host: SSHHost) {
        tunnelProcesses.removeValue(forKey: host.id)
        guard !stoppedIntentionally.contains(host.id) else { return }
        logger.info("Tunnel to \(host.target, privacy: .public) dropped, reconnecting")
        scheduleReconnect(for: host)
    }

    private func scheduleReconnect(for host: SSHHost) {
        let delay = min(tunnelBackoff[host.id] ?? 1, 60)
        tunnelBackoff[host.id] = min(delay * 2, 60)

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            await MainActor.run {
                guard !self.stoppedIntentionally.contains(host.id) else { return }
                self.launchTunnelProcess(for: host)
            }
        }
    }
}
