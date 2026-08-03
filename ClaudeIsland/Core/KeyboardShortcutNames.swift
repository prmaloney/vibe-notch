//
//  KeyboardShortcutNames.swift
//  ClaudeIsland
//
//  Global keyboard shortcut definitions
//

import AppKit
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// Toggle the notch open/closed and focus it from anywhere.
    // Hyper (⇧⌃⌥⌘) + ' — Hyper avoids the plain-modifier namespace and the
    // apostrophe key is rarely bound by launcher tools like Raycast.
    static let toggleNotch = Self(
        "toggleNotch",
        default: .init(.quote, modifiers: [.shift, .control, .option, .command])
    )
}
