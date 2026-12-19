import SwiftUI
import DaymailBridge

struct ComposeReplyRequest: Identifiable {
    let id = UUID()
    let messageID: String
    let accountID: String
    let recipients: [String]
    let instruction: String
    let draftBody: String
    let turns: [ReplyTurn]
    fileprivate let editorBody: String
}

struct ComposeReplyTurn: Identifiable {
    let request: ComposeReplyRequest
    let body: String
    let notices: [String]
    var id: UUID { request.id }
}

@MainActor
final class ComposeEditor: ObservableObject {
    @Published var draft: ComposeDraft {
        didSet {
            if draft.id != oldValue.id { openedWithAuthoredBody = draft.canReplaceReplyText }
            if draft.id != oldValue.id || draft.accountID != oldValue.accountID || draft.inReplyToID != oldValue.inReplyToID
                || draft.to != oldValue.to || draft.cc != oldValue.cc || draft.bcc != oldValue.bcc {
                resetConversation()
            }
        }
    }
    @Published var panelOpen = false
    @Published var instruction = ""
    @Published private(set) var turns: [ComposeReplyTurn] = []
    @Published private(set) var pending: ComposeReplyRequest?
    @Published private(set) var failure: (request: ComposeReplyRequest, message: String)?
    private var generation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var openedWithAuthoredBody: Bool
    private var applied: (id: UUID, before: String, after: String, protectedTail: String?)?

    init(draft: ComposeDraft) {
        self.draft = draft
        openedWithAuthoredBody = draft.canReplaceReplyText
    }

    func beginReply(instruction: String) -> ComposeReplyRequest? {
        guard let messageID = draft.inReplyToID, pending == nil else { return nil }
        let request = ComposeReplyRequest(
            messageID: messageID, accountID: draft.accountID, recipients: [draft.to, draft.cc, draft.bcc],
            instruction: instruction.trimmingCharacters(in: .whitespacesAndNewlines),
            draftBody: editableReply ?? "",
            turns: turns.suffix(8).map { ReplyTurn(instruction: $0.request.instruction, body: $0.body) },
            editorBody: draft.body
        )
        failure = nil
        pending = request
        return request
    }

    @discardableResult
    func requestReply(_ instruction: String, using client: MailClient) -> Task<Void, Never>? {
        requestReply(instruction, onTimeout: { request in
            client.recordReplyTimeout(messageID: request.messageID, accountID: request.accountID)
        }) { request in
            try await client.suggestReply(to: request.messageID, accountID: request.accountID,
                draftBody: request.draftBody, turns: request.turns, instruction: request.instruction,
                recipients: request.recipients)
        }
    }

    @discardableResult
    func requestReply(_ instruction: String, timeout: Duration = .seconds(120),
                      onTimeout: @escaping @MainActor (ComposeReplyRequest) -> Void = { _ in },
                      generate: @escaping @MainActor (ComposeReplyRequest) async throws -> ReplySuggestion) -> Task<Void, Never>? {
        guard let request = beginReply(instruction: instruction) else { return nil }
        generation = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await generate(request)
                try Task.checkCancellation()
                self?.receiveReply(result.body, notices: result.notices, for: request)
            } catch {
                self?.failReply(error.localizedDescription, for: request)
            }
        }
        // A provider can remain suspended after cancellation. End the preview's wait independently.
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.pending?.id == request.id else { return }
            onTimeout(request)
            self.stopReply(request, message: "The reply took too long. You can retry or keep writing.")
        }
        return generation
    }

    func stopReply(_ request: ComposeReplyRequest, message: String = "Reply generation stopped.") {
        guard pending?.id == request.id else { return }
        generation?.cancel()
        failReply(message, for: request)
    }

    func receiveReply(_ body: String, notices: [String] = [], for request: ComposeReplyRequest) {
        guard pending?.id == request.id else { return }
        turns.append(ComposeReplyTurn(request: request, body: body, notices: notices))
        endRequest()
    }

    func failReply(_ error: String, for request: ComposeReplyRequest) {
        guard pending?.id == request.id else { return }
        failure = (request, error)
        endRequest()
    }

    func cancelRequest() {
        generation?.cancel()
        endRequest()
    }

    private func endRequest() {
        generation = nil
        deadline?.cancel()
        deadline = nil
        pending = nil
    }

    func resetConversation() {
        cancelRequest()
        failure = nil
        turns = []
        applied = nil
        instruction = ""
        panelOpen = false
    }

    func isCurrent(_ turn: ComposeReplyTurn) -> Bool {
        turn.request.accountID == draft.accountID && turn.request.messageID == draft.inReplyToID
            && turn.request.editorBody == draft.body
    }

    func isApplied(_ turn: ComposeReplyTurn) -> Bool {
        applied?.id == turn.id && applied?.after == draft.body
    }

    // Once we have inserted above an opaque older draft, its exact suffix marks the
    // boundary for further revisions, including manual edits to the new reply.
    private var protectedTail: String? {
        if openedWithAuthoredBody || draft.canReplaceReplyText { return nil }
        if let applied, applied.protectedTail == nil, applied.after == draft.body { return nil }
        if let tail = applied?.protectedTail, draft.body.hasSuffix("\n\n" + tail) { return tail }
        return draft.body
    }

    private var editableReply: String? {
        guard let tail = protectedTail else { return draft.body }
        let suffix = "\n\n" + tail
        guard draft.body.hasSuffix(suffix) else { return nil }
        return String(draft.body.dropLast(suffix.count))
    }

    var applyTitle: String {
        guard let editableReply else { return "Insert Above Existing Text" }
        return editableReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Insert Reply" : "Replace Reply"
    }

    @discardableResult
    func apply(_ turn: ComposeReplyTurn, undoManager: UndoManager?) -> Bool {
        guard turns.contains(where: { $0.id == turn.id }), isCurrent(turn), !isApplied(turn) else { return false }
        let before = draft.body
        let tail = protectedTail
        let after = turn.body + (tail.map { "\n\n" + $0 } ?? "")
        applied = (turn.id, before, after, tail)
        setBody(after, undoing: before, manager: undoManager)
        return true
    }

    func undoApplication(_ turn: ComposeReplyTurn, undoManager: UndoManager?) {
        guard isApplied(turn), let applied else { return }
        setBody(applied.before, undoing: applied.after, manager: undoManager)
    }

    private func setBody(_ value: String, undoing previous: String, manager: UndoManager?) {
        let draftID = draft.id
        let accountID = draft.accountID
        manager?.registerUndo(withTarget: self) { [weak manager] editor in
            guard editor.draft.id == draftID, editor.draft.accountID == accountID, editor.draft.body == value else { return }
            editor.setBody(previous, undoing: value, manager: manager)
        }
        manager?.setActionName("Suggested Reply")
        draft.body = value
    }
}
