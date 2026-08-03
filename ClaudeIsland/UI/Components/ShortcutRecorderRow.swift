//
//  ShortcutRecorderRow.swift
//  ClaudeIsland
//
//  Global keyboard shortcut recorder for the settings menu.
//
//  We roll our own recorder UI instead of using `KeyboardShortcuts.Recorder`.
//  That built-in recorder is an NSSearchField that relies on becoming the
//  window's first responder and receiving key events through the normal
//  responder chain. Our notch lives in a borderless `.nonactivatingPanel`
//  with `becomesKeyOnlyIfNeeded = true`, which starves that field of focus,
//  so recording never captured keystrokes (and its cancel "x" was dead too).
//
//  This version installs a local NSEvent monitor while recording, so it
//  captures keys regardless of first-responder state, then persists via the
//  KeyboardShortcuts programmatic API. The Carbon-backed global registration
//  (and the AppDelegate handler) are unchanged.
//

import AppKit
import KeyboardShortcuts
import SwiftUI

struct ShortcutRecorderRow: View {
    let icon: String
    let label: String
    let name: KeyboardShortcuts.Name

    @State private var isHovered = false
    @State private var isRecording = false
    @State private var shortcut: KeyboardShortcuts.Shortcut?
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(textColor)
                .frame(width: 16)

            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(textColor)

            Spacer()

            // Recorder field
            Button(action: toggleRecording) {
                Text(fieldText)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundColor(fieldTextColor)
                    .frame(minWidth: 92)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(isRecording ? 0.16 : 0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(
                                isRecording ? TerminalColors.green : Color.clear,
                                lineWidth: 1
                            )
                    )
            }
            .buttonStyle(.plain)

            // Clear button
            if shortcut != nil && !isRecording {
                Button(action: clear) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.35))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovered ? Color.white.opacity(0.08) : Color.clear)
        )
        .onHover { isHovered = $0 }
        .onAppear {
            shortcut = KeyboardShortcuts.getShortcut(for: name)
        }
        .onDisappear(perform: stopMonitor)
    }

    // MARK: - Display

    private var fieldText: String {
        if isRecording {
            return "Press keys…"
        }
        return shortcut.map { "\($0)" } ?? "Record Shortcut"
    }

    private var fieldTextColor: Color {
        if isRecording {
            return TerminalColors.green
        }
        return shortcut == nil ? .white.opacity(0.4) : .white.opacity(0.9)
    }

    private var textColor: Color {
        .white.opacity(isHovered ? 1.0 : 0.7)
    }

    // MARK: - Recording

    private func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        isRecording = true
        // Disable the global handler so the shortcut we're recording doesn't fire.
        KeyboardShortcuts.disable(name)

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            // Ignore pure modifier changes; wait for an actual key.
            guard event.type == .keyDown else { return nil }

            // Escape cancels recording without changing anything.
            if event.keyCode == 53, event.modifierFlags.ks_isEmptyIgnoringSystemFlags {
                stopRecording()
                return nil
            }

            guard let recorded = KeyboardShortcuts.Shortcut(event: event) else {
                NSSound.beep()
                return nil
            }

            // Require at least one real modifier so plain letters don't bind.
            guard event.modifierFlags.ks_hasRecordableModifier else {
                NSSound.beep()
                return nil
            }

            shortcut = recorded
            KeyboardShortcuts.setShortcut(recorded, for: name)
            stopRecording()
            return nil // Swallow the event so it doesn't leak to the app.
        }
    }

    private func stopRecording() {
        isRecording = false
        KeyboardShortcuts.enable(name)
        stopMonitor()
    }

    private func stopMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func clear() {
        shortcut = nil
        KeyboardShortcuts.setShortcut(nil, for: name)
    }
}

// MARK: - Modifier helpers

private extension NSEvent.ModifierFlags {
    /// Modifiers we accept as part of a recordable shortcut.
    static let ks_recordable: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    /// True when no recordable modifier and no system flags are set.
    var ks_isEmptyIgnoringSystemFlags: Bool {
        intersection(.ks_recordable).isEmpty
    }

    /// True when at least one command/control/option modifier is held.
    /// Shift alone is not enough (matches system behavior), but Hyper
    /// (⇧⌃⌥⌘) and Meh (⇧⌃⌥) both qualify because they include ⌃/⌥.
    var ks_hasRecordableModifier: Bool {
        !intersection([.command, .control, .option]).isEmpty
    }
}
