//
//  SearchShortcutRow.swift
//  ClaudeIsland
//
//  Settings row for customizing the key that opens search over the
//  instances list. Matches TerminalAppPickerRow / ClaudeDirPickerRow style.
//

import SwiftUI

struct SearchShortcutRow: View {
    @State private var isHovered = false
    @State private var key: String = String(AppSettings.searchTriggerKey)

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundColor(textColor)
                .frame(width: 16)

            Text("Search Shortcut")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(textColor)

            Spacer()

            TextField("", text: $key)
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .frame(width: 28)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.white.opacity(0.06))
                )
                .onChange(of: key) { _, newValue in
                    guard let first = newValue.last else { return }
                    key = String(first)
                    AppSettings.searchTriggerKey = first
                }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovered ? Color.white.opacity(0.08) : Color.clear)
        )
        .onHover { isHovered = $0 }
        .onAppear { key = String(AppSettings.searchTriggerKey) }
    }

    private var textColor: Color {
        .white.opacity(isHovered ? 1.0 : 0.7)
    }
}
