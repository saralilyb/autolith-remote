import SwiftUI

struct SessionComposer: View {
    @Bindable var connection: Connection
    let session: Session
    @State private var editRevision = 0
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var pickingModel = false
    @State private var photos: [ComposerPhoto] = []
    @State private var files: [ComposerFile] = []
    @AppStorage(ChatTextSize.storageKey) private var chatTextSize = ChatTextSize.followsSystem
    @Environment(\.dynamicTypeSize) private var systemTextSize
    private var draft: String { connection.drafts[session.id] ?? "" }
    private var binding: Binding<String> { Binding(get: { draft }, set: { connection.drafts[session.id] = $0 }) }
    private var lisp: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("(") }
    private var context: ComposerContext? { ComposerContext(text: draft, caret: selection.location) }
    private var matches: [CompletionOption] {
        guard let context else { return [] }
        return Array(connection.completions.filter { $0.name.lowercased().hasPrefix(context.prefix.lowercased()) }
            .sorted { $0.name < $1.name }.prefix(6))
    }
    private var hasText: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var hasAttachments: Bool { !photos.isEmpty || !files.isEmpty }
    /// A stopped session still accepts a message: sending wakes it first.
    private var canSend: Bool {
        (hasText || hasAttachments) && !(lisp && hasAttachments)
            && connection.online && !connection.isBusy(session.id)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !matches.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(matches) { item in
                            Button { accept(item) } label: {
                                VStack(alignment: .leading) {
                                    Text(item.name).font(.system(.callout, design: .monospaced))
                                    if !item.hint.isEmpty { Text(item.hint).font(.caption).foregroundStyle(.secondary) }
                                }.padding(8)
                            }.buttonStyle(.bordered).accessibilityHint(item.description)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
            if hasAttachments {
                ComposerPhotoStrip(photos: $photos, files: $files)
            }
            // The field takes the full width; attach and send sit in the control row below,
            // which the model and permission pickers already occupy.
            PromptEditor(text: binding, selection: $selection, lisp: lisp, textSize: ChatTextSize.size(chatTextSize, system: systemTextSize),
                         editRevision: editRevision, send: { send($0) }, complete: { text, caret in
                guard let context = ComposerContext(text: text, caret: caret.location),
                      let item = connection.completions.filter({ $0.name.lowercased().hasPrefix(context.prefix.lowercased()) })
                        .sorted(by: { $0.name < $1.name }).first else { return nil }
                return replacement(item, text: text, context: context)
            })
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 24))
            .overlay(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Message or (Lisp expression)").foregroundStyle(.secondary)
                        .lineLimit(1).padding(.horizontal, 13).padding(.top, 12)
                        .chatTextSize(chatTextSize)
                        .allowsHitTesting(false)
                }
            }
            .modifier(ComposerInputGlass())
            ComposerGlassGroup {
                HStack(spacing: 10) {
                    ComposerPhotoButton(photos: $photos, files: $files, enabled: !lisp && connection.online)
                    HStack(spacing: 12) {
                        Button { pickingModel = true } label: {
                            HStack(spacing: 4) {
                                Text(ComposerLabels.model(session.model)).lineLimit(1).truncationMode(.middle)
                                Image(systemName: "chevron.down").font(.caption2)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Model, \(session.model)")
                        .accessibilityIdentifier("composer-model")
                        Spacer(minLength: 0)
                        Menu {
                            ForEach(PermissionMode.allCases) { mode in
                                Button {
                                    Task { _ = await connection.selectPermissions(mode, session: session) }
                                } label: {
                                    if mode == session.permissionMode { Label(mode.title, systemImage: "checkmark") }
                                    else { Text(mode.title) }
                                }
                                .accessibilityHint(mode.explanation)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(session.permissionMode?.title ?? session.permissions).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption2)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Permissions, \(session.permissionMode?.title ?? session.permissions)")
                        .accessibilityIdentifier("composer-permissions")
                        Menu {
                            ForEach(session.supportedEfforts ?? [], id: \.self) { effort in
                                Button {
                                    Task { _ = await connection.selectEffort(effort, session: session) }
                                } label: {
                                    if effort == session.effort { Label(effort.capitalized, systemImage: "checkmark") }
                                    else { Text(effort.capitalized) }
                                }
                            }
                        } label: {
                            Label(session.effort?.capitalized ?? "Effort", systemImage: "slider.horizontal.3")
                                .lineLimit(1)
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .disabled(session.supportedEfforts?.isEmpty != false)
                        .accessibilityLabel("Reasoning effort, \(session.effort ?? "unavailable")")
                        .accessibilityIdentifier("composer-effort")
                    }
                    .font(.caption).foregroundStyle(.secondary).buttonStyle(.plain)
                    .disabled(!session.isRunning || !connection.online || connection.isBusy(session.id))
                    ComposerSendButton(lisp: lisp, busy: connection.isBusy(session.id), enabled: canSend) {
                        // Hide the keyboard first: this commits pending autocorrection to the draft being sent.
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        send()
                    }
                }
            }
            if lisp {
                Label(hasAttachments ? "Attachments go with a message, not with Lisp" : "Lisp runs in this session on your computer",
                      systemImage: "terminal").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 12).padding(.top, 8)
            .padding(.bottom, 4)
            .frame(maxWidth: 900).frame(maxWidth: .infinity)
            .onAppear { selection = NSRange(location: (draft as NSString).length, length: 0) }
            .sheet(isPresented: $pickingModel) { ModelPicker(connection: connection, session: session) }
    }
    private func accept(_ item: CompletionOption) {
        guard let context else { return }
        accept(item, text: draft, context: context)
    }
    private func accept(_ item: CompletionOption, text: String, context: ComposerContext) {
        let result = replacement(item, text: text, context: context)
        binding.wrappedValue = result.0
        selection = result.1
        editRevision += 1
    }
    private func replacement(_ item: CompletionOption, text: String, context: ComposerContext) -> (String, NSRange) {
        let replacement = item.name + (item.name.hasSuffix(")") ? "" : " ")
        return ((text as NSString).replacingCharacters(in: context.range, with: replacement),
                NSRange(location: context.range.location + (replacement as NSString).length, length: 0))
    }
    private func send(_ nativeText: String? = nil) {
        let message = nativeText ?? draft
        let attached = photos
        let attachedFiles = files
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAttachments,
              !(lisp && hasAttachments),
              connection.online, !connection.isBusy(session.id) else { return }
        let donate = !lisp && !message.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
        let sequence = connection.events[session.id]?.compactMap { Int($0.id) }.max() ?? 0
        let wake = !session.isRunning
        Task {
            if await connection.control("tell", id: session.id, message: message, photos: attached.map(\.jpeg),
                                        files: attachedFiles.map(\.payload), wake: wake) {
                if draft == message { binding.wrappedValue = ""; selection = NSRange(location: 0, length: 0); editRevision += 1 }
                photos.removeAll { sent in attached.contains { $0.id == sent.id } }
                files.removeAll { sent in attachedFiles.contains { $0.id == sent.id } }
                if #available(iOS 27.0, macOS 27.0, *), donate {
                    await SiriInteractionDonation.sent(text: message, session: session, connection: connection, after: sequence)
                }
            }
        }
    }
}

extension View {
    /// Float the composer over the bottom of the conversation. On iOS 26 the
    /// scroll edge effect then sits behind the glass instead of fading the
    /// last lines above it.
    @ViewBuilder func composerBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: bar)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0, content: bar)
        }
    }
}

/// Group the two glass surfaces so the system can render them together.
private struct ComposerGlassGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: 12) { content() }
        } else {
            content()
        }
    }
}

struct ComposerInputGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        }
    }
}

struct ComposerSendButton: View {
    let lisp: Bool
    let busy: Bool
    let enabled: Bool
    let send: () -> Void

    private var label: some View {
        ZStack {
            if busy { ProgressView().controlSize(.small) }
            else { Image(systemName: lisp ? "play.fill" : "arrow.up").font(.system(size: 17, weight: .semibold)) }
        }
        .frame(width: 40, height: 40)
        .foregroundStyle(enabled ? Color.white : Color.secondary)
        .contentShape(Circle())
    }

    var body: some View {
        Button(action: send) {
            if #available(iOS 26.0, macOS 26.0, *) {
                label.glassEffect(.regular.tint(enabled ? .accentColor : .gray.opacity(0.15)).interactive(), in: .circle)
            } else {
                label.background(enabled ? Color.accentColor : Color.gray.opacity(0.15), in: Circle())
            }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(lisp ? "Run Lisp" : "Send prompt")
        .accessibilityIdentifier("composer-send")
        .keyboardShortcut(.return, modifiers: .command)
    }
}

enum ComposerLabels {
    /// A shorter model name for the control row, such as "Opus 5.5" for "claude-opus-5-5".
    /// Other models keep their name without any provider prefix.
    static func model(_ name: String) -> String {
        let bare = name.split(separator: "/").last.map(String.init) ?? name
        guard bare.hasPrefix("claude-") else { return bare }
        var parts = bare.dropFirst("claude-".count).split(separator: "-").map(String.init)
        if parts.count >= 3, let minor = parts.last, Int(minor) != nil, Int(parts[parts.count - 2]) != nil {
            parts[parts.count - 2] += "." + minor
            parts.removeLast()
        }
        return parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
