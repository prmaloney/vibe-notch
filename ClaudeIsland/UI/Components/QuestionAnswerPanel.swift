//
//  QuestionAnswerPanel.swift
//  ClaudeIsland
//
//  In-place answer buttons for a pending AskUserQuestion permission request.
//  Styled after the Allow/Deny pills (InlineApprovalButtons/ChatApprovalBar),
//  generalized to N options across one or more questions.
//

import SwiftUI

/// Stacked answer UI for one or more pending questions from an AskUserQuestion
/// tool call. Answers are collected and reported in order via `onSelect` -
/// only the first unanswered question is interactive at any time.
struct QuestionAnswerPanel: View {
    let questions: [QuestionItem]
    let onSelect: (_ questionIndex: Int, _ optionIndex: Int) -> Void
    /// Called once all questions are answered and the user explicitly submits -
    /// the CLI's own picker lands on a "Review your answers... Submit answers /
    /// Cancel" screen after the last question, so this needs its own action
    /// rather than auto-submitting.
    let onSubmit: () -> Void

    /// Question index -> chosen option index. Purely local UI state; once the
    /// tool actually completes the whole panel unmounts with the phase change,
    /// so nothing here needs to be reconciled with the session store.
    @State private var answeredIndices: [Int: Int] = [:]
    @State private var didSubmit = false

    private var activeQuestionIndex: Int {
        for i in questions.indices where answeredIndices[i] == nil {
            return i
        }
        return questions.count
    }

    private var allAnswered: Bool {
        !questions.isEmpty && answeredIndices.count == questions.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(questions.enumerated()), id: \.offset) { index, question in
                QuestionBlock(
                    question: question,
                    selectedOptionIndex: answeredIndices[index],
                    isActive: index == activeQuestionIndex,
                    onSelect: { optionIndex in
                        guard answeredIndices[index] == nil else { return }
                        answeredIndices[index] = optionIndex
                        onSelect(index, optionIndex)
                    }
                )
            }

            if allAnswered {
                SubmitPill(isSubmitted: didSubmit) {
                    guard !didSubmit else { return }
                    didSubmit = true
                    onSubmit()
                }
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
    }
}

private struct SubmitPill: View {
    let isSubmitted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(isSubmitted ? "Submitted" : "Submit")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isSubmitted ? .white.opacity(0.4) : .black)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSubmitted ? Color.white.opacity(0.1) : Color.white.opacity(0.9))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isSubmitted)
    }
}

private struct QuestionBlock: View {
    let question: QuestionItem
    let selectedOptionIndex: Int?
    let isActive: Bool
    let onSelect: (Int) -> Void

    @State private var showOptions = false

    private var isAnswered: Bool { selectedOptionIndex != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let header = question.header, !header.isEmpty {
                Text(header)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(TerminalColors.amber.opacity(0.9))
            }
            Text(question.question)
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.6))
                .lineLimit(2)

            HStack(spacing: 6) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { optionIndex, option in
                    OptionPill(
                        label: option.label,
                        isSelected: selectedOptionIndex == optionIndex
                    ) {
                        onSelect(optionIndex)
                    }
                    .disabled(!isActive)
                    .opacity(showOptions ? 1 : 0)
                    .scaleEffect(showOptions ? 1 : 0.8)
                }
            }
        }
        .opacity(isActive || isAnswered ? 1 : 0.35)
        .onAppear {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                showOptions = true
            }
        }
    }
}

private struct OptionPill: View {
    let label: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundColor(isSelected ? .black : .white.opacity(0.6))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSelected ? Color.white.opacity(0.9) : Color.white.opacity(0.1))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
