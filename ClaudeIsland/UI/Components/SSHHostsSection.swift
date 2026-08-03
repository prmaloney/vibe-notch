//
//  SSHHostsSection.swift
//  ClaudeIsland
//
//  Settings row for configuring SSH hosts to monitor Claude Code sessions
//  on remotely. Expands inline (matching ClaudeDirPickerRow's style) into a
//  list of configured hosts, each with a Deploy button, plus an add-host form.
//

import SwiftUI

struct SSHHostsSection: View {
    @ObservedObject private var store = SSHHostStore.shared
    @ObservedObject private var manager = SSHHostManager.shared

    @State private var isExpanded = false
    @State private var isHovered = false
    @State private var newName = ""
    @State private var newTarget = ""

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 12))
                        .foregroundColor(textColor)
                        .frame(width: 16)

                    Text("SSH Hosts")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(textColor)

                    Spacer()

                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.4))

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.4))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(isHovered ? Color.white.opacity(0.08) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }

            if isExpanded {
                VStack(spacing: 4) {
                    ForEach(store.hosts) { host in
                        SSHHostRow(
                            host: host,
                            deployState: manager.deployStates[host.id] ?? .idle,
                            onDeploy: { Task { await manager.deploy(host: host) } },
                            onRemove: {
                                manager.stopTunnel(for: host.id)
                                store.removeHost(id: host.id)
                            }
                        )
                    }

                    AddHostRow(name: $newName, target: $newTarget, onAdd: addHost)
                }
                .padding(.leading, 28)
                .padding(.trailing, 4)
                .padding(.top, 4)
            }
        }
    }

    private var summary: String {
        store.hosts.isEmpty ? "None" : "\(store.hosts.count)"
    }

    private var textColor: Color {
        .white.opacity(isHovered ? 1.0 : 0.7)
    }

    private func addHost() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        let target = newTarget.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return }
        store.addHost(name: name.isEmpty ? target : name, target: target)
        newName = ""
        newTarget = ""
    }
}

// MARK: - Host Row

private struct SSHHostRow: View {
    let host: SSHHost
    let deployState: DeployState
    let onDeploy: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(isHovered ? 1.0 : 0.8))
                Text(host.target)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.35))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            deployButton

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.35))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.white.opacity(0.06) : Color.clear)
        )
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var deployButton: some View {
        switch deployState {
        case .idle:
            Button(action: onDeploy) {
                Text(host.deployedAt != nil ? "Redeploy" : "Deploy")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.white))
            }
            .buttonStyle(.plain)

        case .deploying(let step):
            HStack(spacing: 6) {
                ProgressView()
                    .scaleEffect(0.4)
                    .frame(width: 10, height: 10)
                Text(step)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(1)
            }

        case .success:
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(TerminalColors.green)
                Text("Deployed")
                    .font(.system(size: 11))
                    .foregroundColor(TerminalColors.green)
            }

        case .failure(let message):
            Button(action: onDeploy) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 10))
                        .foregroundColor(Color(red: 1.0, green: 0.4, blue: 0.4))
                    Text("Retry")
                        .font(.system(size: 11))
                        .foregroundColor(Color(red: 1.0, green: 0.4, blue: 0.4))
                }
            }
            .buttonStyle(.plain)
            .help(message)
        }
    }
}

// MARK: - Add Host Row

private struct AddHostRow: View {
    @Binding var name: String
    @Binding var target: String
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            TextField("Name", text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.06)))
                .frame(width: 72)

            TextField("user@host", text: $target)
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.06)))
                .onSubmit(onAdd)

            Button(action: onAdd) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(target.trimmingCharacters(in: .whitespaces).isEmpty ? .white.opacity(0.2) : .white.opacity(0.7))
            }
            .buttonStyle(.plain)
            .disabled(target.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.top, 2)
    }
}
