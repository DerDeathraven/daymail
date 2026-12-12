import DaymailBridge
import SwiftUI

struct MessageDisplayState {
    var visualStyle: MailVisualStyle?
    var isPlain = false
    var showsRemoteImages = false
    var showsQuotedHistory = false
}

private struct PlainTextFold: Equatable, Sendable {
    let body: String
    let earlierSnippet: String

    @concurrent func prepared() async -> String? {
        guard !Task.isCancelled else { return nil }
        return ConversationQuoteText.foldingHistory(in: body, earlierSnippet: earlierSnippet)
    }
}

struct MessageBody: View {
    @Environment(\.openURL) private var openURL
    @AppStorage("mail.lastVisualStyle") private var lastVisualStyle: MailVisualStyle = .original
    let message: MessageItem
    @Binding var display: MessageDisplayState
    let compose: (ComposeDraft) -> Void
    var checkSourceRisk: (() async throws -> Bool)?
    var earlierSnippet: String?
    var compactPreview = false
    @State private var formatError: String?
    @State private var htmlLayout: (messageID: String, height: CGFloat)?
    @State private var hasRemoteImages = false
    @State private var hasHTMLQuotedHistory = false
    @State private var preparedFold: (request: PlainTextFold, text: String?)?
    @State private var pendingURL: URL?
    @State private var urlToCheck: URL?

    private var canFoldHistory: Bool {
        earlierSnippet != nil && !ConversationQuoteText.isForward(subject: message.subject)
    }

    private var visualStyle: Binding<MailVisualStyle?> {
        Binding(get: { display.isPlain ? nil : (display.visualStyle ?? lastVisualStyle) }, set: { style in
            formatError = nil
            var next = display
            next.isPlain = style == nil
            if let style {
                next.visualStyle = style
                lastVisualStyle = style
            }
            display = next
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let html = message.htmlBody, !html.isEmpty {
                if !compactPreview {
                    Picker("Display format", selection: visualStyle) {
                        Text("Original").tag(Optional(MailVisualStyle.original))
                        Text("Reader").tag(Optional(MailVisualStyle.reader))
                        Text("Plain Text").tag(nil as MailVisualStyle?)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .accessibilityIdentifier("message.displayFormat")
                    .onAppear {
                        if display.visualStyle == nil { display.visualStyle = lastVisualStyle }
                    }
                }
                if let style = visualStyle.wrappedValue {
                    if canFoldHistory && (hasHTMLQuotedHistory || display.showsQuotedHistory) { historyButton }
                    if !compactPreview && hasRemoteImages && !display.showsRemoteImages {
                        Button("Show Images") { display.showsRemoteImages = true }
                            .controlSize(.small)
                            .help("Load remote images for this message.")
                            .accessibilityIdentifier("message.showImages")
                    }
                    let hidesHistory = canFoldHistory && !display.showsQuotedHistory
                    let measured = htmlLayout?.messageID == message.id ? htmlLayout?.height : nil
                    ZStack(alignment: .topLeading) {
                        SafeMailHTML(html: html, style: style, inlineImages: message.inlineImages,
                                     showsRemoteImages: display.showsRemoteImages,
                                     remoteImagesFound: { hasRemoteImages = $0 }, openLink: openLink,
                                     heightChanged: { htmlLayout = (message.id, $0) }, failure: { reason in
                            formatError = reason
                            display.isPlain = true
                        }, hidesQuotedHistory: hidesHistory, quotedHistoryFound: { hasHTMLQuotedHistory = $0 })
                            .id(message.id)
                            .frame(maxWidth: .infinity)
                            .frame(height: measured ?? 32)
                            .opacity(measured == nil ? 0 : 1)
                            .accessibilityHidden(measured == nil)
                            .allowsHitTesting(measured != nil)
                        if measured == nil { formattedPreview(hidesHistory: hidesHistory) }
                    }
                } else {
                    plainText
                }
            } else {
                plainText
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: urlToCheck) {
            guard let url = urlToCheck, let checkSourceRisk else { return }
            let needsConfirmation = (try? await checkSourceRisk()) ?? true
            guard !Task.isCancelled, urlToCheck == url else { return }
            urlToCheck = nil
            openWebLink(url, needsConfirmation: needsConfirmation)
        }
        .alert("Open this link?", isPresented: Binding(get: { pendingURL != nil }, set: {
            if !$0 { pendingURL = nil }
        }), presenting: pendingURL) { url in
            Button("Cancel", role: .cancel) {}
            Button("Open") { openURL(url) }
        } message: { url in
            Text(verbatim: url.absoluteString)
        }
    }

    private func openLink(_ url: URL) {
        if let draft = ComposeDraft(mailURL: url, accountID: message.accountID) {
            compose(draft)
        } else if let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                  let host = url.host, !host.isEmpty {
            if checkSourceRisk != nil { urlToCheck = url }
            else { openWebLink(url, needsConfirmation: message.hasRiskWarning) }
        }
    }

    private func openWebLink(_ url: URL, needsConfirmation: Bool) {
        if needsConfirmation { pendingURL = url }
        else { openURL(url) }
    }

    @ViewBuilder private func formattedPreview(hidesHistory: Bool) -> some View {
        // Flattened text can lose the HTML markers that identify quoted replies.
        // In that case wait for the renderer to apply the conversation's visibility setting.
        let text = message.body.isEmpty ? message.snippet : message.body
        let excerpt = hidesHistory ? "" : text.prefix(800).trimmingCharacters(in: .whitespacesAndNewlines)
        if excerpt.isEmpty {
            ProgressView("Formatting message…").controlSize(.small)
        } else {
            Text(verbatim: excerpt).font(.body).lineSpacing(4).lineLimit(6)
                .textSelection(.enabled)
        }
    }

    private var plainText: some View {
        let fullText = message.body.isEmpty ? (message.snippet.isEmpty ? "No displayable text." : message.snippet) : message.body
        let request = canFoldHistory ? PlainTextFold(body: message.body, earlierSnippet: earlierSnippet ?? "") : nil
        let folded = preparedFold?.request == request ? preparedFold?.text : nil
        let visibleText: String
        if display.showsQuotedHistory {
            visibleText = fullText
        } else if let request, preparedFold?.request != request {
            // Avoid laying out a long quoted thread just before replacing it with its author's reply.
            visibleText = String(fullText.prefix(2_000))
        } else {
            visibleText = folded ?? fullText
        }
        return VStack(alignment: .leading, spacing: 6) {
            if let formatError { Text(formatError).font(.caption).foregroundStyle(.secondary) }
            if folded != nil { historyButton }
            Text(verbatim: visibleText)
                .textSelection(.enabled).font(.system(size: 16)).lineSpacing(5)
        }
        .task(id: request) {
            guard let request else { preparedFold = nil; return }
            guard preparedFold?.request != request else { return }
            let text = await request.prepared()
            if !Task.isCancelled { preparedFold = (request, text) }
        }
    }

    private var historyButton: some View {
        Button(display.showsQuotedHistory ? "Hide quoted history" : "Show quoted history") {
            display.showsQuotedHistory.toggle()
        }
        .controlSize(.small)
        .accessibilityIdentifier("message.quotedHistory." + message.id)
    }
}

extension TriageBand {
    var symbol: String {
        switch self {
        case .safe: "checkmark.shield.fill"
        case .suspicious: "exclamationmark.triangle.fill"
        case .scam: "exclamationmark.octagon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .safe: .green
        case .suspicious: .orange
        case .scam: .red
        }
    }
}

extension MessageItem {
    var riskLabel: String {
        switch riskBand {
        case .safe: "Looks safe"
        case .suspicious: risk == "spam" ? "Suspected spam" : "Suspicious"
        case .scam: "Obvious scam"
        case nil: requiresReview || !analysisSource.isEmpty ? "Needs review" : "Awaiting analysis"
        }
    }

    var hasRiskWarning: Bool { riskBand == .scam || riskBand == .suspicious }
}

struct MailRiskIcon: View {
    let message: MessageItem

    var body: some View {
        Image(systemName: message.riskBand?.symbol ?? "questionmark.circle")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(message.riskBand?.tint ?? .secondary)
            .accessibilityLabel("Triage: \(message.riskLabel)")
            .help(message.riskBand == .safe ? "Looks safe · Completed triage found no warning signs." : message.riskLabel)
    }
}

extension ComposeDraft {
    init?(mailURL: URL, accountID: String = "") {
        guard mailURL.scheme?.lowercased() == "mailto",
              let components = URLComponents(url: mailURL, resolvingAgainstBaseURL: false) else { return nil }
        let values = Dictionary(grouping: components.queryItems ?? [], by: { $0.name.lowercased() })
        self.init()
        self.accountID = accountID
        to = ([components.path] + (values["to"] ?? []).compactMap(\.value)).filter { !$0.isEmpty }.joined(separator: ", ")
        cc = (values["cc"] ?? []).compactMap(\.value).joined(separator: ", ")
        bcc = (values["bcc"] ?? []).compactMap(\.value).joined(separator: ", ")
        subject = values["subject"]?.first?.value ?? ""
        body = values["body"]?.first?.value ?? ""
    }
}
