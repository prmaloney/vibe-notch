//
//  SSHHostStore.swift
//  ClaudeIsland
//
//  Persists the user's configured SSH hosts (JSON-encoded array in
//  UserDefaults, following the single-struct pattern ScreenSelector already
//  uses for ScreenIdentifier).
//

import Combine
import Foundation

@MainActor
class SSHHostStore: ObservableObject {
    static let shared = SSHHostStore()

    @Published private(set) var hosts: [SSHHost] = []

    private let storageKey = "sshHosts"

    private init() {
        load()
    }

    func addHost(name: String, target: String) {
        hosts.append(SSHHost(name: name, target: target))
        save()
    }

    func removeHost(id: UUID) {
        hosts.removeAll { $0.id == id }
        save()
    }

    func markDeployed(id: UUID, at date: Date) {
        guard let index = hosts.firstIndex(where: { $0.id == id }) else { return }
        hosts[index].deployedAt = date
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([SSHHost].self, from: data) else {
            return
        }
        hosts = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}
