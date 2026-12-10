import SwiftUI
import DaymailBridge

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
    var authenticatedDomain: String? = nil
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
                CachedSenderProfile(accountID: accountID, address: selected, message: message,
                                    authenticatedDomain: authenticatedDomain)
                    .id(selected)
            } else {
                Text(message == nil ? "Enter a recipient to see their profile." : "No external correspondent in this message.")
                    .font(.callout).foregroundStyle(.secondary).padding(14)
            }
        }
        .onChange(of: addresses) { _, addresses in
            if let picked, !addresses.contains(picked) { self.picked = nil }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct CachedSenderProfile: View {
    @EnvironmentObject private var client: MailClient
    let accountID: String
    let address: String
    let message: MessageItem?
    let authenticatedDomain: String?
    @State private var profile: SenderProfileItem?
    @State private var error: String?
    @State private var limit = 20
    @State private var loaded = false
    @State private var source: SenderInteractionItem?

    private var isSender: Bool { message?.isProfileSender(address) == true }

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
        let revision: Int
        let limit: Int
        let tags: [MailSmartTag]?
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if kind != .person {
                    Label(kind == .newsletter ? "Newsletter" : "Company mail",
                          systemImage: kind == .newsletter ? "newspaper" : "building.2")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(name).font(.headline).textSelection(.enabled)
                        .accessibilityIdentifier("profile.name")
                    if address.caseInsensitiveCompare(name) != .orderedSame {
                        Text(address).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let detail = profile?.detail, !detail.isEmpty {
                        Text(detail).font(.callout).textSelection(.enabled)
                    }
                    if isSender, let domain = authenticatedDomain {
                        Label("Sender domain authenticated", systemImage: "checkmark.seal")
                            .font(.caption)
                            .help("The receiving mail service authenticated \(domain) for this message.")
                            .accessibilityIdentifier("profile.authenticatedDomain")
                    }
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                switch kind {
                case .person:
                    history
                case .company, .newsletter:
                    statistics
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("profile.content")
        .task(id: Refresh(revision: client.state.profileRevision, limit: limit, tags: message?.smartTags)) {
            do {
                let latest = try await client.senderProfile(accountID: accountID, address: address,
                                                            selectedMessageID: message?.id, limit: limit)
                try Task.checkCancellation()
                profile = latest
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loaded = true
        }
        .sheet(item: $source) { item in
            ProfileSource(accountID: accountID, id: item.sourceID)
        }
    }

    @ViewBuilder private var history: some View {
        if let profile, let latest = profile.history.first {
            let exchange = profile.history.prefix(4).prefix { $0.conversationID == latest.conversationID }
            Text("Last time you spoke").font(.subheadline.weight(.semibold))
            ForEach(exchange.reversed()) { item in
                interaction(item)
            }
            if profile.history.count > exchange.count {
                Text("Earlier interactions").font(.subheadline.weight(.semibold)).padding(.top, 4)
                ForEach(profile.history.dropFirst(exchange.count)) { item in
                    interaction(item)
                }
            }
            if profile.hasMore {
                Button("Show earlier interactions") { limit += 20 }
                    .buttonStyle(.link)
            }
        } else if error == nil {
            if loaded {
                Text(client.state.modelInstalled
                     ? "No earlier exchanges summarized yet."
                     : "Install the local model in Settings → Intelligence to summarize earlier exchanges.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading contact history")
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
                        MessageBody(message: message)
                    }.padding(20).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let error {
                ContentUnavailableView("Source unavailable", systemImage: "envelope", description: Text(error))
            } else {
                ProgressView("Opening source message…").frame(maxHeight: .infinity)
            }
        }
        .frame(minWidth: 380, idealWidth: 560, minHeight: 300, idealHeight: 440)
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
