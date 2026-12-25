import SwiftUI

/// A request from the session to run something, shown above the composer until someone answers it.
struct ApprovalCard: View {
    let approval: SessionApproval
    let answering: Bool
    let answer: (String) -> Void
    @State private var reviewing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(approval.heading, systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
            if let entry = approval.entry, !entry.isEmpty {
                // Keep long commands out of the fixed-height composer bar.
                Button { reviewing = true } label: {
                    HStack(alignment: .top) {
                        Text(verbatim: entry)
                            .font(.system(.footnote, design: .monospaced))
                            .lineLimit(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the full request")
                .sheet(isPresented: $reviewing) {
                    NavigationStack {
                        ScrollView {
                            Text(verbatim: entry)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .navigationTitle("Full request")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { reviewing = false }
                            }
                        }
                    }
                }
                .onChange(of: approval.id) { reviewing = false }
            }
            HStack(spacing: 8) {
                if let primary = approval.primary {
                    Button(SessionApproval.label(primary)) { answer(primary.value) }
                        .buttonStyle(.borderedProminent)
                }
                if let refusal = approval.refusal {
                    Button(SessionApproval.label(refusal), role: .destructive) { answer(refusal.value) }
                        .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
                if answering { ProgressView() }
                if !approval.others.isEmpty {
                    Menu {
                        ForEach(approval.others) { option in
                            Button { answer(option.value) } label: {
                                Text(SessionApproval.label(option))
                                if let description = option.description, !description.isEmpty { Text(description) }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").imageScale(.large)
                    }
                    .accessibilityLabel("More choices")
                }
            }
            .controlSize(.small)
            .disabled(answering)
        }
        .padding(12)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}
