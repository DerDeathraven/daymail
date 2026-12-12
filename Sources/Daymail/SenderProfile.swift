import SwiftUI
import DaymailBridge

struct SidebarHistoryPreview {
    static let contact = Self(pageSize: 3)
    static let conversation = Self(pageSize: 5)

    private let pageSize: Int
    private(set) var limit: Int
    var isExpanded: Bool { limit > pageSize }

    private init(pageSize: Int) {
        self.pageSize = pageSize
        self.limit = pageSize
    }

    mutating func expand() { limit += pageSize }
    mutating func collapse() { limit = pageSize }

    func indices(around selection: Int, total: Int) -> Range<Int> {
        let count = min(limit, total)
        let first = min(max(0, selection - count / 2), total - count)
        return first..<(first + count)
    }
}

extension MessageItem {
    private var profileFrom: String {
        sender.contains("@") || sender.contains("<") ? sender : senderAddress
    }

    func profileAddresses(excluding owner: String) -> [String] {
        let participants = isConversationSent
            ? [recipients, cc, bccRecipients ?? ""]
            : [profileFrom, recipients, cc]
        let addresses = MailClient.profileAddresses(participants, excluding: owner)
        guard isConversationSent else { return addresses }
        let from = MailClient.profileAddresses([profileFrom], excluding: "")
        return addresses.filter { !from.contains($0) }
    }

    fileprivate func isProfileSender(_ address: String) -> Bool {
        guard !isConversationSent else { return false }
        return MailClient.profileAddresses([profileFrom], excluding: "") == [address]
    }
}

struct SenderProfilePanel: View {
    let accountID: String
    let addresses: [String]
    let message: MessageItem?
    @State private var picked: String?

    private var selected: String? {
        if let picked, addresses.contains(picked) { return picked }
        return addresses.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selected {
                if addresses.count > 1 {
                    Picker("Contact", selection: Binding(get: { selected }, set: { picked = $0 })) {
                        ForEach(addresses, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.menu).controlSize(.small).padding(10)
                    .accessibilityIdentifier("profile.contactPicker")
                    Divider()
                }
                CachedSenderProfile(accountID: accountID, address: selected, message: message)
                    .id([accountID, selected])
            } else {
                Text(message == nil ? "Enter a recipient to see their profile." : "No external correspondent in this message.")
                    .font(.callout).foregroundStyle(.secondary).padding(14)
            }
        }
        .onChange(of: addresses) { _, addresses in
            if let picked, !addresses.contains(picked) { self.picked = nil }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct CachedSenderProfile: View {
    @EnvironmentObject private var client: MailClient
    let accountID: String
    let address: String
    let message: MessageItem?
    @State private var preview = SidebarHistoryPreview.contact
    @State private var loaded: Loaded?
    @State private var source: SenderInteractionItem?
    @State private var showsEarlier = false

    private var isSender: Bool { message?.isProfileSender(address) == true }
    // History and domain authentication both belong to the selected message.
    private var current: Loaded? { loaded?.messageID == message?.id ? loaded : nil }
    private var profile: SenderProfileItem? { current?.profile }
    private var error: String? { current?.error }

    private var name: String {
        if let name = profile?.displayName, !name.isEmpty { return name }
        if isSender, let from = message?.sender {
            let display = from.prefix(while: { $0 != "<" }).trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !display.isEmpty { return display }
        }
        return address
    }

    private var kind: SenderProfileKind {
        if isSender, message?.smartTags.contains(.newsletter) == true { return .newsletter }
        return profile?.kind ?? .person
    }

    private struct Refresh: Equatable {
        let messageID: String?
        let revision: Int
        let limit: Int
        let tags: [MailSmartTag]?
    }

    private struct Loaded {
        let messageID: String?
        let profile: SenderProfileItem?
        let error: String?
        let limit: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if kind != .person && message == nil {
                Label(kind == .newsletter ? "Newsletter" : "Company mail",
                      systemImage: kind == .newsletter ? "newspaper" : "building.2")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 10) {
                if message != nil {
                    Image(systemName: identitySymbol).font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.tint)
                        .frame(width: 32, height: 32)
                        .background(Color.accentColor.opacity(0.10), in: Circle())
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.headline).textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("profile.name")
                    if kind != .person && message != nil {
                        Text(kind == .newsletter ? "Newsletter" : "Company mail")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if address.caseInsensitiveCompare(name) != .orderedSame {
                        Text(address).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let detail = profile?.detail, !detail.isEmpty {
                        Text(detail).font(.callout).textSelection(.enabled)
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if isSender, let profile, let domain = client.authenticatedDomain(for: profile) {
                Label("Sender domain authenticated", systemImage: "checkmark.seal")
                    .font(.callout)
                    .help("The receiving mail service authenticated \(domain) for this message.")
                    .accessibilityIdentifier("profile.authenticatedDomain")
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            if message != nil { PhonebookContextView(address: address, foldsCard: true) }
            Divider()
            switch kind {
            case .person:
                lastInteraction
            case .company, .newsletter:
                statistics
            }
            if message == nil { PhonebookContextView(address: address) }
            if kind == .person, let profile, profile.history.count > 1 {
                if message == nil {
                    Text("Earlier interactions").font(.subheadline.weight(.semibold))
                    earlierInteractions(profile)
                } else {
                    Divider()
                    DisclosureGroup(isExpanded: $showsEarlier) {
                        earlierInteractions(profile).padding(.top, 8)
                    } label: {
                        Label("Earlier interactions", systemImage: "clock.arrow.circlepath")
                            .font(.subheadline.weight(.semibold))
                    }.accessibilityIdentifier("profile.earlierInteractions")
                }
            }
        }
        .padding(message == nil ? 14 : 16).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("profile.content")
        .task(id: Refresh(messageID: message?.id, revision: client.state.profileRevision, limit: preview.limit, tags: message?.smartTags)) {
            let requestedLimit = preview.limit
            do {
                let latest = try await client.senderProfile(accountID: accountID, address: address,
                                                            selectedMessageID: message?.id, limit: requestedLimit)
                try Task.checkCancellation()
                loaded = Loaded(messageID: message?.id, profile: latest, error: nil, limit: requestedLimit)
            } catch {
                guard !Task.isCancelled else { return }
                loaded = Loaded(messageID: message?.id, profile: profile, error: error.localizedDescription, limit: requestedLimit)
            }
        }
        .sheet(item: $source) { item in
            ProfileSource(accountID: accountID, id: item.sourceID)
                .id([accountID, item.sourceID])
        }
    }

    private var identitySymbol: String {
        switch kind {
        case .person: "person.fill"
        case .company: "building.2"
        case .newsletter: "newspaper"
        }
    }

    @ViewBuilder private var lastInteraction: some View {
        if let profile, let latest = profile.history.first {
            VStack(alignment: .leading, spacing: 8) {
                Label("Last time you spoke", systemImage: "clock")
                    .labelStyle(.titleAndIcon).font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("profile.lastInteraction")
                interaction(latest)
            }
        } else if error == nil {
            if current != nil {
                Text(client.state.modelInstalled
                     ? "No earlier exchanges summarized yet."
                     : "Install the local model in Settings → Intelligence to summarize earlier exchanges.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading contact history")
            }
        }
    }

    private func earlierInteractions(_ profile: SenderProfileItem) -> some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(profile.history.dropFirst()) { item in
                interaction(item)
            }
            if profile.hasMore {
                Button("Expand to see more") { preview.expand() }
                    .buttonStyle(.link)
                    .disabled(current?.limit != preview.limit)
                    .accessibilityHint("Show more interactions with this contact")
                    .accessibilityIdentifier("profile.expandHistory")
            }
            if preview.isExpanded {
                Button("Show less") { preview.collapse() }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("profile.collapseHistory")
            }
        }
    }

    private func interaction(_ item: SenderInteractionItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Label(item.isOutgoing ? "Sent" : "Received", systemImage: item.isOutgoing ? "arrow.up.right" : "arrow.down.left")
                Text(item.date, format: .dateTime.month(.abbreviated).day().year())
            }.font(.caption).foregroundStyle(.secondary)
            Text(item.summary).font(.callout).textSelection(.enabled)
            Button("View message") { source = item }
                .buttonStyle(.link).font(.caption)
                .help(item.subject)
                .accessibilityLabel("View message: \(item.subject)")
                .accessibilityIdentifier("profile.source." + item.sourceID)
        }
    }

    @ViewBuilder private var statistics: some View {
        if let stats = profile?.statistics {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(stats.received) received").font(.headline.monospacedDigit())
                Text("From \(stats.senderScope) in this account’s synced mail")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                LabeledContent("First received", value: stats.firstReceived.formatted(date: .abbreviated, time: .omitted))
                LabeledContent("Last received", value: stats.lastReceived.formatted(date: .abbreviated, time: .omitted))
                Text("Updated \(stats.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }.font(.callout)
        } else if error == nil {
            Text("Statistics will appear after the daily update.").font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct ProfileSource: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    let accountID: String
    let id: String
    @State private var message: MessageItem?
    @State private var error: String?
    @State private var display = MessageDisplayState()
    @State private var linkedDraft: ComposeDraft?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Source message").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            if let message {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(message.subject.isEmpty ? "(No subject)" : message.subject).font(.title2.weight(.semibold))
                        Text(message.sender).font(.headline)
                        Text(message.date.formatted(date: .long, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        if let risk = message.riskBand {
                            Label(message.riskLabel, systemImage: risk.symbol).font(.caption).foregroundStyle(risk.tint)
                        }
                        if !message.recipients.isEmpty { Text("To  " + message.recipients).font(.callout) }
                        if !message.cc.isEmpty { Text("Cc  " + message.cc).font(.callout) }
                        Divider()
                        MessageBody(message: message, display: $display, compose: { linkedDraft = $0 }, checkSourceRisk: {
                            let band = try await client.profileSourceRiskBand(accountID: accountID, id: id)
                            try Task.checkCancellation()
                            self.message?.riskBand = band
                            return band == .suspicious || band == .scam
                        })
                    }.padding(20).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let error {
                ContentUnavailableView("Source unavailable", systemImage: "envelope", description: Text(error))
            } else {
                ProgressView("Opening source message…").frame(maxHeight: .infinity)
            }
        }
        .frame(minWidth: 380, idealWidth: 560, minHeight: 300, idealHeight: 440)
        .sheet(item: $linkedDraft) { draft in
            Composer(draft: draft)
        }
        .task(id: id) {
            do {
                let item = try await client.profileSource(accountID: accountID, id: id)
                try Task.checkCancellation()
                message = item
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }
}
