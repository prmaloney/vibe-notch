//
//  SessionDiscovery.swift
//  ClaudeIsland
//
//  Finds already-running Claude processes at app startup so idle sessions
//  (waiting for user input, and therefore not firing any hook events) show
//  up immediately instead of only appearing on their next hook event.
//

import Foundation

struct DiscoveredSession: Sendable {
    let sessionId: String
    let cwd: String
    let pid: Int
}

struct SessionDiscovery: Sendable {
    static let shared = SessionDiscovery()

    private init() {}

    /// Scan running processes for `claude` CLI instances and match each one
    /// to its most recently active transcript file to recover a session id.
    func discoverRunningSessions() -> [DiscoveredSession] {
        let tree = ProcessTreeBuilder.shared.buildTree()
        let selfPid = Int(Foundation.ProcessInfo.processInfo.processIdentifier)

        var discovered: [DiscoveredSession] = []

        for (pid, info) in tree {
            guard pid != selfPid, info.command.lowercased().contains("claude") else { continue }
            guard let cwd = ProcessTreeBuilder.shared.getWorkingDirectory(forPid: pid) else { continue }
            guard let sessionId = latestSessionId(forCwd: cwd) else { continue }

            discovered.append(DiscoveredSession(sessionId: sessionId, cwd: cwd, pid: pid))
        }

        return discovered
    }

    /// The most recently modified `.jsonl` transcript directly under the
    /// project directory for `cwd` (subagent transcripts live in a nested
    /// subdirectory and are intentionally excluded).
    private func latestSessionId(forCwd cwd: String) -> String? {
        let projectDir = cwd.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
        let dirURL = ClaudePaths.projectsDir.appendingPathComponent(projectDir)

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }

        var bestSessionId: String?
        var bestMtime: Date = .distantPast

        for url in entries where url.pathExtension == "jsonl" {
            guard let mtime = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
                continue
            }
            if mtime > bestMtime {
                bestMtime = mtime
                bestSessionId = url.deletingPathExtension().lastPathComponent
            }
        }

        return bestSessionId
    }
}
