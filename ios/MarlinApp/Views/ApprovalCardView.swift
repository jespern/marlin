import MarlinCore
import SwiftUI

struct ApprovalCardView: View {
    let approval: ApprovalRequest
    let onDecide: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("!")
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .foregroundStyle(MarlinTheme.yellow)
                Text(approval.tool)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(MarlinTheme.fg)
                Spacer()
                Text("APPROVAL")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(MarlinTheme.yellow)
            }

            if !approval.summary.isEmpty {
                Text(approval.summary)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(MarlinTheme.code)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(MarlinTheme.bg)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 8) {
                Button("Approve") { onDecide("once") }
                    .buttonStyle(.borderedProminent)
                    .tint(MarlinTheme.green)
                    .foregroundStyle(MarlinTheme.bg)

                if approval.allowAlways {
                    Button("Always") { onDecide("always") }
                        .buttonStyle(.bordered)
                        .tint(MarlinTheme.accent)
                }

                Spacer()

                Button("Deny", role: .destructive) { onDecide("deny") }
                    .buttonStyle(.bordered)
                    .tint(MarlinTheme.red)
            }
            .font(.subheadline.weight(.medium))
        }
        .padding(12)
        .background(MarlinTheme.panel2)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(MarlinTheme.yellow.opacity(0.45), lineWidth: 1)
        )
    }
}

struct QuestionCardView: View {
    let question: QuestionRequest
    let onAnswer: (String) -> Void

    @State private var customAnswer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.question)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(MarlinTheme.fg)

            VStack(spacing: 6) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { idx, option in
                    Button {
                        onAnswer(option)
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(idx + 1).")
                                .font(.system(.caption, design: .monospaced).weight(.bold))
                                .foregroundStyle(MarlinTheme.accent)
                            Text(option)
                                .font(.subheadline)
                                .foregroundStyle(MarlinTheme.fg)
                                .multilineTextAlignment(.leading)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(MarlinTheme.panel)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(MarlinTheme.line, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                TextField("Or type a custom reply…", text: $customAnswer)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(MarlinTheme.bg)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onSubmit { submitCustom() }

                Button("Send") { submitCustom() }
                    .buttonStyle(.borderedProminent)
                    .tint(MarlinTheme.accent)
                    .foregroundStyle(MarlinTheme.bg)
                    .disabled(customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(MarlinTheme.panel2)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(MarlinTheme.accent.opacity(0.45), lineWidth: 1)
        )
    }

    private func submitCustom() {
        let trimmed = customAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        customAnswer = ""
        onAnswer(trimmed)
    }
}
