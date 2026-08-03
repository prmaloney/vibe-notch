//
//  SSHHost.swift
//  ClaudeIsland
//
//  A user-configured remote host to monitor Claude Code sessions on over SSH.
//

import Foundation

struct SSHHost: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String

    /// Anything valid after `ssh` - e.g. "user@host" or an alias from ~/.ssh/config.
    /// Auth is assumed to already work non-interactively (keys/agent); the app
    /// never prompts for or stores credentials.
    var target: String

    /// Set once the script + hooks have been successfully installed on this host.
    var deployedAt: Date?

    init(id: UUID = UUID(), name: String, target: String, deployedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.target = target
        self.deployedAt = deployedAt
    }

    /// Stable identifier tagging every event/payload from this host
    /// (baked into its deployed script copy) - not the same as `id`, which
    /// can't survive a re-add of the "same" host with a new UUID.
    var hostId: String {
        target.lowercased()
    }
}
