//
//  Settings.swift
//  ClaudeIsland
//
//  App settings manager using UserDefaults
//

import Foundation

/// Available notification sounds
enum NotificationSound: String, CaseIterable {
    case none = "None"
    case pop = "Pop"
    case ping = "Ping"
    case tink = "Tink"
    case glass = "Glass"
    case blow = "Blow"
    case bottle = "Bottle"
    case frog = "Frog"
    case funk = "Funk"
    case hero = "Hero"
    case morse = "Morse"
    case purr = "Purr"
    case sosumi = "Sosumi"
    case submarine = "Submarine"
    case basso = "Basso"

    /// The system sound name to use with NSSound, or nil for no sound
    var soundName: String? {
        self == .none ? nil : rawValue
    }
}

/// Terminal app to launch when connecting to an SSH session with no local match.
enum PreferredTerminal: String, CaseIterable {
    case systemDefault = "System Default"
    case ghostty = "Ghostty"

    /// Bundle identifier to launch directly, or nil to fall back to whatever
    /// app is registered as the default handler for `.command` files.
    var bundleIdentifier: String? {
        switch self {
        case .systemDefault: return nil
        case .ghostty: return "com.mitchellh.ghostty"
        }
    }
}

enum AppSettings {
    private static let defaults = UserDefaults.standard

    // MARK: - Keys

    private enum Keys {
        static let notificationSound = "notificationSound"
        static let claudeDirectoryName = "claudeDirectoryName"
        static let preferredTerminal = "preferredTerminal"
        static let searchTriggerKey = "searchTriggerKey"
    }

    // MARK: - Notification Sound

    /// The sound to play when Claude finishes and is ready for input
    static var notificationSound: NotificationSound {
        get {
            guard let rawValue = defaults.string(forKey: Keys.notificationSound),
                  let sound = NotificationSound(rawValue: rawValue) else {
                return .pop // Default to Pop
            }
            return sound
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.notificationSound)
        }
    }

    // MARK: - Claude Directory

    /// The name of the Claude config directory under the user's home folder.
    /// Defaults to ".claude" (standard Claude Code installation).
    /// Change to ".claude-internal" (or similar) for enterprise/custom distributions.
    static var claudeDirectoryName: String {
        get {
            let value = defaults.string(forKey: Keys.claudeDirectoryName) ?? ""
            return value.isEmpty ? ".claude" : value
        }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespaces), forKey: Keys.claudeDirectoryName)
        }
    }

    // MARK: - Preferred Terminal

    /// Terminal app used when opening a new connection to an SSH session
    /// that has no locally-running terminal matched to it.
    static var preferredTerminal: PreferredTerminal {
        get {
            guard let rawValue = defaults.string(forKey: Keys.preferredTerminal),
                  let terminal = PreferredTerminal(rawValue: rawValue) else {
                return .systemDefault
            }
            return terminal
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.preferredTerminal)
        }
    }

    // MARK: - Search Trigger Key

    /// Key that opens the search field over the instances list. Local to
    /// this app's key monitor only (never a global hotkey), so a bare
    /// character is safe to use without hijacking it system-wide.
    static var searchTriggerKey: Character {
        get {
            let value = defaults.string(forKey: Keys.searchTriggerKey) ?? ""
            return value.first ?? "/"
        }
        set {
            defaults.set(String(newValue), forKey: Keys.searchTriggerKey)
        }
    }
}
