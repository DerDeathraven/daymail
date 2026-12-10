import SwiftUI
import UniformTypeIdentifiers
import DaymailBridge

struct Composer: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.undoManager) private var undoManager
    @StateObject private var editor: ComposeEditor
    @State private var showCopies: Bool
    @State private var profileVisible: Bool?
    @State private var showOriginal = false
    @State private var attachFiles = false
    @State private var askDiscard = false
    @State private var finishing = false
    @State private var status = ""
    @State private var errorText = ""
    @State private var showErrorDetails = false
    @State private var revision = 0
    @FocusState private var focus: Field?
    private enum Field { case message, refinement }

    init(draft: ComposeDraft) {
        self.init(editor: ComposeEditor(draft: draft))
    }

    init(editor: ComposeEditor) {
        _editor = StateObject(wrappedValue: editor)
        _showCopies = State(initialValue: !editor.draft.cc.isEmpty || !editor.draft.bcc.isEmpty)
    }

    private var draft: ComposeDraft { editor.draft }
    private var profileAddresses: [String] {
        let owner = client.state.accounts.first { $0.id == draft.accountID }?.settings.address ?? ""
        return MailClient.profileAddresses([draft.to, draft.cc, draft.bcc], excluding: owner)
    }

    private var showsProfile: Bool {
        !editor.panelOpen && (profileVisible ?? !profileAddresses.isEmpty)
    }

    private var showsPanel: Bool { editor.panelOpen || showsProfile }

    private var hasRecipients: Bool {
        ![draft.to, draft.cc, draft.bcc].joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var title: String {
        if draft.inReplyToID != nil { return "Reply" }
        return draft.originalMessage == nil ? "New message" : "Forward"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    messageColumn
                    if showsPanel {
                        Divider()
                        Group {
                            if editor.panelOpen {
                                replyPanel
                            } else {
                                VStack(spacing: 0) {
                                    HStack {
                                        Text("Profile").font(.headline)
                                        Spacer()
                                        iconButton("Hide profile", "xmark") { profileVisible = false }
                                    }.padding(.leading, 16).padding(.trailing, 10).frame(height: 44)
                                    Divider()
                                    ScrollView {
                                        SenderProfilePanel(accountID: draft.accountID, addresses: profileAddresses, message: nil)
                                            .id(draft.accountID)
                                    }
                                }
                            }
                        }.frame(width: min(340, max(282, geometry.size.width * 0.35)))
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .frame(minWidth: showsPanel ? 800 : 615, idealWidth: showsPanel ? 920 : 680,
               minHeight: 470, idealHeight: 560)
        .background(ComposeSheetWidth(expanded: showsPanel))
        .presentationSizing(.fitted)
        .disabled(finishing)
        .interactiveDismissDisabled()
        .onChange(of: draft) { _, _ in
            status = ""
            revision += 1
        }
        .onChange(of: errorText) { _, text in showErrorDetails = !text.isEmpty }
        .onDisappear { editor.resetConversation() }
        .task(id: revision) {
            guard revision > 0 else { return }
            do {
                try await Task.sleep(for: .milliseconds(500))
                guard !finishing else { return }
                try await client.perform(.saveDraft(draft))
                if !Task.isCancelled { status = "Draft saved" }
            } catch is CancellationError {} catch {
                if !Task.isCancelled { errorText = error.localizedDescription }
            }
        }
        .fileImporter(isPresented: $attachFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                for url in try result.get() where !draft.attachments.contains(url) {
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey])
                    if info.isRegularFile == true { editor.draft.attachments.append(url) }
                }
            } catch { errorText = error.localizedDescription }
        }
        .confirmationDialog("Discard this draft?", isPresented: $askDiscard) {
            Button("Discard Draft", role: .destructive) { finish(.discardDraft(draft.id)) }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            iconButton("Save draft and close", "xmark.circle.fill") { finish(.saveDraft(draft)) }
                .font(.system(size: 18))
                .accessibilityIdentifier("composer.close")
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.semibold))
                if !errorText.isEmpty {
                    Button("View error", systemImage: "exclamationmark.circle") { showErrorDetails = true }
                        .buttonStyle(.link).font(.caption).foregroundStyle(.red)
                        .accessibilityHint(errorText).help(errorText)
                        .popover(isPresented: $showErrorDetails) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(errorText).textSelection(.enabled)
                                Button("Dismiss") { errorText = "" }
                            }.padding().frame(width: 290)
                        }
                } else if !status.isEmpty {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                iconButton("Attach files", "paperclip") { attachFiles = true }
                iconButton("Discard draft", "trash") { askDiscard = true }
                iconButton(showsProfile ? "Hide recipient profile" : "Show recipient profile", "person.crop.rectangle") {
                    let show = !showsProfile
                    editor.panelOpen = false
                    profileVisible = show
                }
                .accessibilityValue(showsProfile ? "Open" : "Closed")
                .accessibilityIdentifier("composer.profile")
            }
            Divider().frame(height: 22)
            if draft.inReplyToID != nil {
                Button("Suggest Reply", systemImage: "sparkles", action: toggleAssistant)
                    .controlSize(.large).buttonStyle(.bordered)
                    .foregroundStyle(Color.accentColor)
                    .help(editor.panelOpen ? "Hide the reply assistant" : "Open the reply assistant")
                    .accessibilityValue(editor.panelOpen ? "Open" : "Closed")
            }
            Button("Send", systemImage: "paperplane.fill") { finish(.send(draft)) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(focus == .refinement ? nil : KeyboardShortcut(.return, modifiers: .command))
                .disabled(!hasRecipients)
        }
        .padding(.horizontal, 18).frame(height: 64)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func iconButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 26, height: 28).contentShape(Rectangle())
        }.buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel(title).help(title)
    }

    private var messageColumn: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    fieldLabel("From")
                    Picker("From", selection: $editor.draft.accountID) {
                        ForEach(client.state.accounts) { account in
                            Text(account.settings.address).tag(account.id)
                        }
                    }.labelsHidden().fixedSize().controlSize(.small)
                    Spacer()
                    if !showCopies { Button("Cc / Bcc") { showCopies = true }.buttonStyle(.link) }
                }
                field("To", text: $editor.draft.to)
                if showCopies {
                    field("Cc", text: $editor.draft.cc)
                    field("Bcc", text: $editor.draft.bcc)
                }
                Divider()
                field("Subject", text: $editor.draft.subject).fontWeight(.medium)
            }.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            ZStack(alignment: .topLeading) {
                TextEditor(text: $editor.draft.body)
                    .font(.body).scrollContentBackground(.hidden).focused($focus, equals: .message)
                    .accessibilityLabel("Message body")
                if draft.body.isEmpty {
                    Text("Write a message…").foregroundStyle(.tertiary).padding(.leading, 5)
                        .accessibilityHidden(true).allowsHitTesting(false)
                }
            }.padding(.horizontal, 15).padding(.vertical, 15)
            if draft.signature != nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Signature").font(.caption).foregroundStyle(.secondary)
                    TextField("Signature", text: Binding(get: { draft.signature ?? "" }, set: { editor.draft.signature = $0 }),
                              axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...4).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 14)
            }
            if !draft.attachments.isEmpty { attachments }
            if let original = draft.originalMessage { originalMessage(original) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).font(.callout).fontWeight(.regular).foregroundStyle(.secondary)
            .frame(width: 52, alignment: .leading)
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        HStack {
            fieldLabel(label)
            TextField(label, text: text).textFieldStyle(.plain).labelsHidden()
        }
    }

    private var attachments: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(draft.attachments, id: \.self) { url in
                    HStack(spacing: 5) {
                        Image(systemName: "paperclip")
                        Text(url.lastPathComponent).lineLimit(1)
                        Button { editor.draft.attachments.removeAll { $0 == url } } label: {
                            Image(systemName: "xmark.circle.fill")
                        }.buttonStyle(.plain).accessibilityLabel("Remove \(url.lastPathComponent)")
                            .help("Remove attachment")
                    }.font(.caption).padding(6).background(.quaternary, in: Capsule())
                }
            }.padding(.horizontal, 20)
        }.padding(.bottom, 12)
    }

    private func originalMessage(_ original: OriginalMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            DisclosureGroup(isExpanded: $showOriginal) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(original.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                            Text(paragraph.text.isEmpty ? " " : paragraph.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, CGFloat(min(paragraph.depth, 6)) * 10)
                        }
                    }.font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        .padding(.leading, 12).overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
                }.frame(maxHeight: 125).padding(.vertical, 6)
            } label: {
                HStack(spacing: 8) {
                    Text("Original message").font(.callout.weight(.medium))
                    Text(original.sender).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(original.date, format: .dateTime.month(.abbreviated).day().year())
                        .font(.caption).fixedSize()
                }.foregroundStyle(.secondary)
            }.padding(.horizontal, 20).padding(.vertical, 10)
        }
    }

    private var replyPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Reply assistant").font(.headline)
                Spacer()
                iconButton("Hide reply assistant", "xmark") { toggleAssistant() }
            }.padding(.leading, 16).padding(.trailing, 10).frame(height: 44)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if editor.turns.isEmpty, editor.pending == nil, editor.failure == nil {
                            Button("Generate Reply") { requestReply("") }
                        }
                        ForEach(editor.turns) { turn in
                            VStack(alignment: .leading, spacing: 9) {
                                if !turn.request.instruction.isEmpty { userMessage(turn.request.instruction) }
                                Text(turn.request.instruction.isEmpty ? "Suggested reply" : "Revised reply")
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Text(turn.body).lineSpacing(3).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                ForEach(Array(turn.notices.enumerated()), id: \.offset) { _, notice in
                                    Text(notice).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                if turn.id == editor.turns.last?.id { applyControls(turn) }
                            }.id(turn.id)
                        }
                        if let pending = editor.pending {
                            VStack(alignment: .leading, spacing: 10) {
                                if !pending.instruction.isEmpty { userMessage(pending.instruction) }
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text(editor.turns.isEmpty ? "Drafting reply…" : "Revising reply…").foregroundStyle(.secondary)
                                    Button("Stop") { editor.stopReply(pending) }.buttonStyle(.link)
                                }.font(.callout)
                            }.id(pending.id)
                        }
                        if let failure = editor.failure {
                            VStack(alignment: .leading, spacing: 10) {
                                if !failure.request.instruction.isEmpty { userMessage(failure.request.instruction) }
                                Text(failure.message).font(.callout).textSelection(.enabled)
                                Button("Retry") { requestReply(failure.request.instruction) }
                            }.id(failure.request.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                .onChange(of: editor.pending?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
                .onChange(of: editor.turns.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
                .onAppear {
                    if let id = editor.pending?.id ?? editor.failure?.request.id ?? editor.turns.last?.id {
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
            }
            Divider()
            HStack(alignment: .bottom, spacing: 6) {
                TextField("Refine this reply…", text: $editor.instruction, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...4).focused($focus, equals: .refinement)
                    .accessibilityLabel("Refine this reply").submitLabel(.send).onSubmit(submitInstruction)
                    .padding(.leading, 8).padding(.vertical, 6)
                Button(action: submitInstruction) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                        .frame(width: 28, height: 28)
                }.buttonStyle(.borderless)
                    .keyboardShortcut(focus == .refinement ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    .accessibilityLabel("Send refinement").help("Send refinement")
                    .disabled(editor.pending != nil || editor.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(4).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
            .padding(12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { focus = .refinement }
    }

    private func userMessage(_ text: String) -> some View {
        Text(text).font(.callout).textSelection(.enabled).padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private func applyControls(_ turn: ComposeReplyTurn) -> some View {
        if editor.isApplied(turn) {
            HStack {
                Label("Inserted", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                Button("Undo") { editor.undoApplication(turn, undoManager: undoManager) }.buttonStyle(.link)
            }
        } else if editor.isCurrent(turn) {
            Button(editor.applyTitle, systemImage: "arrow.left") {
                if editor.apply(turn, undoManager: undoManager) { focus = .message }
            }.buttonStyle(.bordered)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text("Your draft has changed since this suggestion.").font(.caption).foregroundStyle(.secondary)
                Button("Refresh with Draft") { requestReply("Update the suggested reply using my current draft.") }
                    .disabled(editor.pending != nil)
            }
        }
    }

    private func toggleAssistant() {
        profileVisible = false
        editor.panelOpen.toggle()
        if editor.panelOpen {
            if editor.turns.isEmpty, editor.pending == nil, editor.failure == nil { requestReply("") }
        } else {
            focus = .message
        }
    }

    private func submitInstruction() {
        let instruction = editor.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, editor.pending == nil else { return }
        editor.instruction = ""
        requestReply(instruction)
    }

    private func requestReply(_ instruction: String) {
        editor.requestReply(instruction, using: client)
    }

    private func finish(_ action: ClientAction) {
        guard !finishing else { return }
        finishing = true
        editor.cancelRequest()
        errorText = ""
        Task {
            do {
                try await client.perform(action)
                dismiss()
            } catch {
                errorText = error.localizedDescription
                finishing = false
            }
        }
    }
}

/// A fitted macOS sheet measures its initial content. Resize the existing sheet when
/// the panel toggles so the writing column retains its space and its editing session.
private struct ComposeSheetWidth: NSViewRepresentable {
    let expanded: Bool

    final class WidthView: NSView {
        var expanded = false
        var compactWidth: CGFloat?

        func resize() {
            guard let window, let parent = window.sheetParent else { return }
            let width: CGFloat
            if expanded {
                guard compactWidth == nil else { return }
                compactWidth = window.frame.width
                width = min(parent.frame.width, max(920, window.frame.width))
            } else {
                guard let compactWidth else { return }
                width = min(compactWidth, parent.frame.width)
                self.compactWidth = nil
            }
            var frame = window.frame
            frame.origin.x = parent.frame.midX - width / 2
            frame.size.width = width
            window.setFrame(frame, display: true)
        }
    }

    func makeNSView(context: Context) -> WidthView { WidthView() }

    func updateNSView(_ view: WidthView, context: Context) {
        guard view.expanded != expanded else { return }
        view.expanded = expanded
        DispatchQueue.main.async { [weak view] in view?.resize() }
    }
}
