//
//  ClaudeInstancesView.swift
//  ClaudeIsland
//
//  Minimal instances list matching Dynamic Island aesthetic
//

import Combine
import os.log
import SwiftUI

private let navLogger = Logger(subsystem: "com.claudeisland", category: "InstancesNav")

struct ClaudeInstancesView: View {
    @ObservedObject var sessionMonitor: ClaudeSessionMonitor
    @ObservedObject var viewModel: NotchViewModel
    /// stableIds of sessions that finished and haven't been acknowledged yet (like an unread marker).
    var recentlyFinishedIds: Set<String> = []
    /// Called when a row is acknowledged (focused or its chat opened), clearing its unread highlight.
    var onAcknowledgeFinished: (String) -> Void = { _ in }

    /// Keyboard-selected row (stableId). Nil means nothing selected yet.
    @State private var selectedId: String?
    /// Local key monitor, active only while this list is on screen.
    @State private var keyMonitor: Any?

    /// Whether the search field is showing, toggled by AppSettings.searchTriggerKey.
    @State private var isSearchActive = false
    @State private var searchText = ""
    @FocusState private var isSearchFieldFocused: Bool
    /// Cached filter result, recomputed only when the query or session list
    /// changes - not on every render (e.g. arrow-key selection changes),
    /// since the filter itself scans each session's recent messages.
    @State private var cachedSearchResults: [SessionState] = []

    var body: some View {
        if sessionMonitor.instances.isEmpty {
            emptyState
        } else {
            instancesList
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text("No sessions")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white.opacity(0.4))

            Text("Run claude in terminal")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.25))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noMatchesState: some View {
        VStack(spacing: 8) {
            Text("No matches")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white.opacity(0.4))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    // MARK: - Instances List

    /// Priority: active (approval/processing/compacting) > waitingForInput > idle
    /// Secondary sort: by last user message date (stable - doesn't change when agent responds)
    /// Note: approval requests stay in their date-based position to avoid layout shift
    private var sortedInstances: [SessionState] {
        sessionMonitor.instances.sorted { a, b in
            let priorityA = phasePriority(a.phase)
            let priorityB = phasePriority(b.phase)
            if priorityA != priorityB {
                return priorityA < priorityB
            }
            // Sort by last user message date (more recent first)
            // Fall back to lastActivity if no user messages yet
            let dateA = a.lastUserMessageDate ?? a.lastActivity
            let dateB = b.lastUserMessageDate ?? b.lastActivity
            return dateA > dateB
        }
    }

    /// Lower number = higher priority
    /// Approval requests share priority with processing to maintain stable ordering
    private func phasePriority(_ phase: SessionPhase) -> Int {
        switch phase {
        case .waitingForApproval, .processing, .compacting: return 0
        case .waitingForInput: return 1
        case .idle, .ended: return 2
        }
    }

    /// Sessions matching the active search query, by title or a recent message.
    /// Falls back to the full sorted list when search isn't active/empty.
    /// Backed by `cachedSearchResults` - see that property's comment.
    private var searchResults: [SessionState] {
        isSearchActive && !searchText.isEmpty ? cachedSearchResults : sortedInstances
    }

    private func recomputeSearchResults() {
        guard isSearchActive, !searchText.isEmpty else { return }
        let query = searchText.lowercased()
        cachedSearchResults = sortedInstances.filter { session in
            session.displayTitle.lowercased().contains(query)
                || session.chatItems.suffix(50).contains { searchableText($0).lowercased().contains(query) }
        }
    }

    /// Plain-text content of a chat item, for search matching.
    private func searchableText(_ item: ChatHistoryItem) -> String {
        switch item.type {
        case .user(let text), .assistant(let text), .thinking(let text):
            return text
        case .toolCall(let tool):
            return tool.inputPreview + " " + (tool.result ?? "")
        case .image, .interrupted:
            return ""
        }
    }

    private var instancesList: some View {
        VStack(spacing: 0) {
            if isSearchActive {
                searchField
            }
            if isSearchActive, searchResults.isEmpty {
                noMatchesState
            } else {
                resultsScrollView
            }
        }
        .onAppear { startKeyMonitor() }
        .onDisappear { stopKeyMonitor() }
        .onChange(of: searchText) { _, _ in recomputeSearchResults() }
        .onChange(of: sessionMonitor.instances) { _, _ in recomputeSearchResults() }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.4))

            TextField("Search sessions", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundColor(.white)
                .focused($isSearchFieldFocused)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(0.06))
        )
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }

    private var resultsScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 2) {
                    ForEach(searchResults) { session in
                        InstanceRow(
                            session: session,
                            isSelected: selectedId == session.stableId,
                            isRecentlyFinished: recentlyFinishedIds.contains(session.stableId),
                            onFocus: { focusSession(session) },
                            onChat: { openChat(session) },
                            onArchive: { archiveSession(session) },
                            onApprove: { approveSession(session) },
                            onReject: { rejectSession(session) },
                            onAnswerQuestion: { questionIndex, optionIndex in
                                answerQuestion(session, questionIndex: questionIndex, optionIndex: optionIndex)
                            },
                            onSubmitQuestion: { submitQuestionAnswers(session) },
                            onRename: { newTitle in renameSession(session, newTitle: newTitle) },
                            onRequestBecomeKey: { viewModel.requestBecomeKey?() },
                            onAcknowledge: { onAcknowledgeFinished(session.stableId) }
                        )
                        .id(session.stableId)
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: selectedId) { _, newId in
                guard let newId else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(newId, anchor: nil)
                }
            }
        }
    }

    // MARK: - Keyboard Navigation

    private func startKeyMonitor() {
        stopKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handleKey(event) ? nil : event
        }
    }

    private func stopKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    /// Returns true if the key was handled (and should be swallowed).
    private func handleKey(_ event: NSEvent) -> Bool {
        // Only drive navigation while the instances list is the active content.
        guard viewModel.status == .opened, viewModel.contentType == .instances else {
            navLogger.notice("key \(event.keyCode) ignored: status/content not active")
            return false
        }

        // Search field takes over: only Escape/arrows/Return are intercepted
        // here, everything else must pass through untouched so the focused
        // TextField receives normal typing.
        if isSearchActive {
            switch event.keyCode {
            case 53: // Escape - close search, not the whole notch
                searchText = ""
                isSearchActive = false
                isSearchFieldFocused = false
                return true
            case 125, 126, 36, 76:
                break // fall through to shared nav handling below
            default:
                return false
            }
        } else if event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                  event.charactersIgnoringModifiers == String(AppSettings.searchTriggerKey) {
            isSearchActive = true
            isSearchFieldFocused = true
            return true
        }

        let list = searchResults
        guard !list.isEmpty else { return false }

        switch event.keyCode {
        case 125: // Down arrow
            moveSelection(by: 1, in: list)
            return true
        case 126: // Up arrow
            moveSelection(by: -1, in: list)
            return true
        case 36, 76: // Return / keypad Enter
            navLogger.notice("Enter: selectedId=\(selectedId ?? "nil", privacy: .public)")
            if let id = selectedId, let session = list.first(where: { $0.stableId == id }) {
                focusSession(session)
                return true
            }
            return false
        default:
            return false
        }
    }

    private func moveSelection(by delta: Int, in list: [SessionState]) {
        let currentIndex = list.firstIndex { $0.stableId == selectedId }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = max(0, min(list.count - 1, currentIndex + delta))
        } else {
            // First press selects the top (down) or bottom (up) row.
            nextIndex = delta > 0 ? 0 : list.count - 1
        }
        selectedId = list[nextIndex].stableId
    }

    // MARK: - Actions

    private func focusSession(_ session: SessionState) {
        onAcknowledgeFinished(session.stableId)
        // Close the notch so focus visibly moves to the terminal.
        viewModel.notchClose()
        Task {
            _ = await TerminalFocusController.shared.focus(session: session)
        }
    }

    private func openChat(_ session: SessionState) {
        onAcknowledgeFinished(session.stableId)
        viewModel.showChat(for: session)
    }

    private func approveSession(_ session: SessionState) {
        sessionMonitor.approvePermission(sessionId: session.sessionId)
    }

    private func rejectSession(_ session: SessionState) {
        sessionMonitor.denyPermission(sessionId: session.sessionId, reason: nil)
    }

    private func answerQuestion(_ session: SessionState, questionIndex: Int, optionIndex: Int) {
        sessionMonitor.answerQuestion(sessionId: session.sessionId, questionIndex: questionIndex, optionIndex: optionIndex)
    }

    private func submitQuestionAnswers(_ session: SessionState) {
        sessionMonitor.submitQuestionAnswers(sessionId: session.sessionId)
    }

    private func archiveSession(_ session: SessionState) {
        sessionMonitor.archiveSession(sessionId: session.sessionId)
    }

    private func renameSession(_ session: SessionState, newTitle: String) {
        sessionMonitor.renameSession(sessionId: session.sessionId, newTitle: newTitle)
    }
}

// MARK: - Instance Row

struct InstanceRow: View {
    let session: SessionState
    var isSelected: Bool = false
    /// Whether this session finished and hasn't been acknowledged yet (unread-style highlight).
    var isRecentlyFinished: Bool = false
    let onFocus: () -> Void
    let onChat: () -> Void
    let onArchive: () -> Void
    let onApprove: () -> Void
    let onReject: () -> Void
    let onAnswerQuestion: (Int, Int) -> Void
    let onSubmitQuestion: () -> Void
    let onRename: (String) -> Void
    let onRequestBecomeKey: () -> Void
    /// Called whenever the row is clicked/selected, to clear `isRecentlyFinished`
    /// even on interactions (like starting a rename) that don't go through onFocus/onChat.
    var onAcknowledge: () -> Void = {}

    @ObservedObject private var sshHostStore = SSHHostStore.shared

    @State private var isHovered = false
    @State private var spinnerPhase = 0
    @State private var isYabaiAvailable = false
    @State private var pendingSingleClick: DispatchWorkItem?
    @State private var isRenaming = false
    @State private var renameText = ""
    @FocusState private var isRenameFieldFocused: Bool

    private let claudeOrange = Color(red: 0.85, green: 0.47, blue: 0.34)
    private let spinnerSymbols = ["·", "✢", "✳", "∗", "✻", "✽"]
    private let spinnerTimer = Timer.publish(every: 0.15, on: .main, in: .common).autoconnect()

    /// Whether we're showing the approval UI
    private var isWaitingForApproval: Bool {
        session.phase.isWaitingForApproval
    }

    /// Whether there's a live, answerable AskUserQuestion - either gated behind
    /// a real permission request, or (in auto-approval configurations) already
    /// running and showing its own picker with no permission ever asked.
    private var isAnsweringQuestion: Bool {
        session.interactiveQuestionContext != nil
    }

    /// Whether the rename button/flow is available - local tmux sessions only,
    /// since there's no SSH send-keys path for remote sessions yet.
    private var canRename: Bool {
        session.isInTmux && session.host == nil
    }

    /// Whether in-row question answering can send keystrokes to this session -
    /// same local-tmux-only restriction as rename.
    private var canAnswerInline: Bool {
        session.isInTmux && session.host == nil
    }

    /// Model / terminal-or-SSH-host / tmux badges, omitting anything unknown.
    /// Each dimension gets its own color so badge type is recognizable at a glance.
    private var metaBadges: [InstanceBadge] {
        var badges: [InstanceBadge] = []

        if let model = session.displayModel {
            badges.append(InstanceBadge(text: model, color: TerminalColors.blue))
        }

        if let hostId = session.host {
            let name = sshHostStore.hosts.first(where: { $0.hostId == hostId })?.name ?? hostId
            badges.append(InstanceBadge(text: name, color: TerminalColors.magenta))
        } else if let terminal = session.terminalAppName {
            badges.append(InstanceBadge(text: terminal, color: .white.opacity(0.55)))
        }

        let tmuxName = session.host != nil
            ? session.remoteTmuxTarget?.split(separator: ":").first.map(String.init)
            : session.localTmuxSessionName
        if let tmuxName {
            badges.append(InstanceBadge(text: tmuxName, color: TerminalColors.green))
        }

        return badges
    }

    /// Status text based on session phase (fallback when no other content)
    private var phaseStatusText: String {
        switch session.phase {
        case .processing:
            return "Processing..."
        case .compacting:
            return "Compacting..."
        case .waitingForInput:
            return isRecentlyFinished ? "Just finished" : "Ready"
        case .waitingForApproval:
            return "Waiting for approval"
        case .idle:
            return "Idle"
        case .ended:
            return "Ended"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                // State indicator on left
                stateIndicator
                    .frame(width: 14)

                // Text content
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if isRenaming {
                            TextField("Title", text: $renameText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .foregroundColor(.white)
                                .focused($isRenameFieldFocused)
                                .onSubmit { confirmRename() }
                        } else {
                            Text(session.displayTitle)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.white)
                                .lineLimit(1)
                        }

                        // Token usage indicator
                        if !isRenaming, session.usage.totalTokens > 0 {
                            Text(session.usage.formattedTotal)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundColor(.white.opacity(0.3))
                        }
                    }

                    // Show tool call when waiting for approval or answering a
                    // question, otherwise last activity
                    if isAnsweringQuestion, let toolName = session.interactiveQuestionContext?.toolName {
                        HStack(spacing: 4) {
                            Text(MCPToolFormatter.formatToolName(toolName))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(TerminalColors.amber.opacity(0.9))
                            Text("Needs your input")
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.5))
                                .lineLimit(1)
                        }
                    } else if isWaitingForApproval, let toolName = session.pendingToolName {
                        // Show tool name in amber + input on same line
                        HStack(spacing: 4) {
                            Text(MCPToolFormatter.formatToolName(toolName))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(TerminalColors.amber.opacity(0.9))
                            if let input = session.pendingToolInput {
                                Text(input)
                                    .font(.system(size: 11))
                                    .foregroundColor(.white.opacity(0.5))
                                    .lineLimit(1)
                            }
                        }
                    } else if let role = session.lastMessageRole {
                        switch role {
                        case "tool":
                            // Tool call - show tool name + input
                            HStack(spacing: 4) {
                                if let toolName = session.lastToolName {
                                    Text(MCPToolFormatter.formatToolName(toolName))
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.5))
                                }
                                if let input = session.lastMessage {
                                    Text(input)
                                        .font(.system(size: 11))
                                        .foregroundColor(.white.opacity(0.4))
                                        .lineLimit(1)
                                }
                            }
                        case "user":
                            // User message - prefix with "You:"
                            HStack(spacing: 4) {
                                Text("You:")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.white.opacity(0.5))
                                if let msg = session.lastMessage {
                                    Text(msg)
                                        .font(.system(size: 11))
                                        .foregroundColor(.white.opacity(0.4))
                                        .lineLimit(1)
                                }
                            }
                        default:
                            // Assistant message - just show text
                            if let msg = session.lastMessage {
                                Text(msg)
                                    .font(.system(size: 11))
                                    .foregroundColor(.white.opacity(0.4))
                                    .lineLimit(1)
                            }
                        }
                    } else if let lastMsg = session.lastMessage {
                        Text(lastMsg)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.4))
                            .lineLimit(1)
                    } else {
                        // Fallback: show phase-based status when no other content
                        Text(phaseStatusText)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.4))
                            .lineLimit(1)
                    }

                    if !metaBadges.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(metaBadges) { badge in
                                BadgePill(badge: badge)
                            }
                        }
                    }
                }

                Spacer(minLength: 0)

                // Action icons, approval buttons, or rename controls
                if isRenaming {
                    RenameControls(
                        onConfirm: { confirmRename() },
                        onCancel: { cancelRename() }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else if isAnsweringQuestion {
                    // Interactive tools like AskUserQuestion - show chat + terminal buttons
                    HStack(spacing: 8) {
                        IconButton(icon: "bubble.left") {
                            onChat()
                        }

                        // Go to Terminal button (only if yabai available)
                        if isYabaiAvailable {
                            TerminalButton(
                                isEnabled: session.isInTmux,
                                onTap: { onFocus() }
                            )
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else if isWaitingForApproval {
                    InlineApprovalButtons(
                        onChat: onChat,
                        onApprove: onApprove,
                        onReject: onReject
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else {
                    HStack(spacing: 8) {
                        // Chat icon - always show
                        IconButton(icon: "bubble.left") {
                            onChat()
                        }

                        // Focus icon (only for tmux instances with yabai)
                        if session.isInTmux && isYabaiAvailable {
                            IconButton(icon: "eye") {
                                onFocus()
                            }
                        }

                        // Archive button - only for idle or completed sessions
                        if session.phase == .idle || session.phase == .waitingForInput {
                            IconButton(icon: "archivebox") {
                                onArchive()
                            }
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }

            if isAnsweringQuestion, canAnswerInline,
               let questions = session.pendingQuestions, !questions.isEmpty {
                QuestionAnswerPanel(questions: questions, onSelect: onAnswerQuestion, onSubmit: onSubmitQuestion)
                    .padding(.leading, 24)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard !isRenaming else { return }
            onAcknowledge()
            // Cancel the pending single-click focus; start renaming instead
            // (chat is still reachable via its own icon button).
            pendingSingleClick?.cancel()
            pendingSingleClick = nil
            if canRename {
                startRename()
            } else {
                onChat()
            }
        }
        .onTapGesture(count: 1) {
            guard !isRenaming else { return }
            onAcknowledge()
            // Defer focus briefly so a following second click can cancel it.
            let work = DispatchWorkItem {
                pendingSingleClick = nil
                onFocus()
            }
            pendingSingleClick = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isWaitingForApproval)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isRenaming)
        .animation(.easeOut(duration: 0.25), value: isRecentlyFinished)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(
                    isSelected ? Color.white.opacity(0.12)
                    : isRecentlyFinished ? TerminalColors.green.opacity(0.1)
                    : (isHovered ? Color.white.opacity(0.06) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isSelected ? TerminalColors.green.opacity(0.6) : Color.clear, lineWidth: 1)
        )
        .onHover { isHovered = $0 }
        .task {
            isYabaiAvailable = await WindowFinder.shared.isYabaiAvailable()
        }
    }

    // MARK: - Rename

    private func startRename() {
        renameText = session.displayTitle
        isRenaming = true
        // The notch may have opened via a background notification, in which
        // case the panel never became key and this text field wouldn't
        // actually receive keystrokes - force it now that we need real input.
        onRequestBecomeKey()
        isRenameFieldFocused = true
    }

    private func confirmRename() {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != session.displayTitle {
            onRename(trimmed)
        }
        isRenaming = false
        renameText = ""
    }

    private func cancelRename() {
        isRenaming = false
        renameText = ""
    }

    @ViewBuilder
    private var stateIndicator: some View {
        if isAnsweringQuestion, session.phase == .processing {
            // Auto-mode: still technically "processing" per the hook stream,
            // but really just blocked on a picker only we can see is pending.
            Text(spinnerSymbols[spinnerPhase % spinnerSymbols.count])
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(TerminalColors.amber)
                .onReceive(spinnerTimer) { _ in
                    spinnerPhase = (spinnerPhase + 1) % spinnerSymbols.count
                }
        } else {
        switch session.phase {
        case .processing, .compacting:
            Text(spinnerSymbols[spinnerPhase % spinnerSymbols.count])
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(claudeOrange)
                .onReceive(spinnerTimer) { _ in
                    spinnerPhase = (spinnerPhase + 1) % spinnerSymbols.count
                }
        case .waitingForApproval:
            Text(spinnerSymbols[spinnerPhase % spinnerSymbols.count])
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(TerminalColors.amber)
                .onReceive(spinnerTimer) { _ in
                    spinnerPhase = (spinnerPhase + 1) % spinnerSymbols.count
                }
        case .waitingForInput:
            if isRecentlyFinished {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(TerminalColors.green)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Circle()
                    .fill(TerminalColors.green)
                    .frame(width: 6, height: 6)
            }
        case .idle, .ended:
            Circle()
                .fill(Color.white.opacity(0.2))
                .frame(width: 6, height: 6)
        }
        }
    }

}

// MARK: - Instance Badges

struct InstanceBadge: Identifiable {
    let text: String
    let color: Color
    var id: String { text }
}

struct BadgePill: View {
    let badge: InstanceBadge

    var body: some View {
        Text(badge.text)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundColor(badge.color)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(badge.color.opacity(0.15))
            )
    }
}

// MARK: - Inline Approval Buttons

/// Compact inline approval buttons with staggered animation
struct InlineApprovalButtons: View {
    let onChat: () -> Void
    let onApprove: () -> Void
    let onReject: () -> Void

    @State private var showChatButton = false
    @State private var showDenyButton = false
    @State private var showAllowButton = false

    var body: some View {
        HStack(spacing: 6) {
            // Chat button
            IconButton(icon: "bubble.left") {
                onChat()
            }
            .opacity(showChatButton ? 1 : 0)
            .scaleEffect(showChatButton ? 1 : 0.8)

            Button {
                onReject()
            } label: {
                Text("Deny")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.6))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(showDenyButton ? 1 : 0)
            .scaleEffect(showDenyButton ? 1 : 0.8)

            Button {
                onApprove()
            } label: {
                Text("Allow")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.9))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(showAllowButton ? 1 : 0)
            .scaleEffect(showAllowButton ? 1 : 0.8)
        }
        .onAppear {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.0)) {
                showChatButton = true
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.05)) {
                showDenyButton = true
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.1)) {
                showAllowButton = true
            }
        }
    }
}

// MARK: - Rename Controls

/// Confirm/cancel buttons shown while a row's inline rename field is active.
/// The pair doubles as the yes/no confirmation before `/rename` is sent.
struct RenameControls: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            IconButton(icon: "xmark") {
                onCancel()
            }
            IconButton(icon: "checkmark") {
                onConfirm()
            }
        }
    }
}

// MARK: - Icon Button

struct IconButton: View {
    let icon: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button {
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isHovered ? .white.opacity(0.8) : .white.opacity(0.4))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isHovered ? Color.white.opacity(0.1) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Compact Terminal Button (inline in description)

struct CompactTerminalButton: View {
    let isEnabled: Bool
    let onTap: () -> Void

    var body: some View {
        Button {
            if isEnabled {
                onTap()
            }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "terminal")
                    .font(.system(size: 8, weight: .medium))
                Text("Go to Terminal")
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(isEnabled ? .white.opacity(0.9) : .white.opacity(0.3))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(isEnabled ? Color.white.opacity(0.15) : Color.white.opacity(0.05))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Terminal Button

struct TerminalButton: View {
    let isEnabled: Bool
    let onTap: () -> Void

    var body: some View {
        Button {
            if isEnabled {
                onTap()
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "terminal")
                    .font(.system(size: 9, weight: .medium))
                Text("Terminal")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(isEnabled ? .black : .white.opacity(0.4))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isEnabled ? Color.white.opacity(0.95) : Color.white.opacity(0.1))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
