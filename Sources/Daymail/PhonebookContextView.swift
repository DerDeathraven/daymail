import AppKit
import Contacts
import DaymailBridge
import SwiftUI

private enum PhonebookLookupKey: EnvironmentKey {
    static let defaultValue: @Sendable (String, Bool) async -> PhonebookResult = { address, request in
        await Phonebook.shared.lookup(address, requestAccess: request)
    }
}

extension EnvironmentValues {
    var phonebookLookup: @Sendable (String, Bool) async -> PhonebookResult {
        get { self[PhonebookLookupKey.self] }
        set { self[PhonebookLookupKey.self] = newValue }
    }
}

struct PhonebookContextView: View {
    let address: String
    var foldsCard = false

    var body: some View {
        PhonebookLookupView(address: address, foldsCard: foldsCard).id(address)
    }
}

private struct PhonebookLookupView: View {
    @Environment(\.phonebookLookup) private var lookup
    let address: String
    let foldsCard: Bool
    @State private var expanded = false
    @State private var result: PhonebookResult?
    @State private var revision = 0
    @State private var requesting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch result {
            case .match(let card):
                if foldsCard {
                    DisclosureGroup(isExpanded: $expanded) {
                        fields(card).padding(.top, 6)
                    } label: {
                        Label("From Contacts", systemImage: "person.crop.rectangle")
                            .font(.subheadline.weight(.semibold))
                    }.accessibilityIdentifier("profile.phonebook")
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("From Contacts", systemImage: "person.crop.rectangle")
                            .font(.caption).foregroundStyle(.secondary)
                        fields(card)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("profile.phonebook")
                }
            case .notRequested:
                Button("Use Contacts") {
                    requesting = true
                    revision += 1
                }
                .buttonStyle(.link).disabled(requesting)
                .help("Look up this email address in Contacts on this Mac.")
                .accessibilityIdentifier("profile.phonebook.request")
            case .denied:
                Text("To show saved contact details, allow Daymail in System Settings → Privacy & Security → Contacts.")
                    .font(.caption).foregroundStyle(.secondary)
            case .restricted:
                Text("Access to Contacts is restricted on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            case .ambiguous:
                Text("Multiple Contacts cards use this email address.")
                    .font(.caption).foregroundStyle(.secondary)
            case .unavailable:
                Button("Retry Contacts lookup") { revision += 1 }
                    .buttonStyle(.link)
            case .noMatch, nil:
                EmptyView()
            }
        }
        .task(id: revision) {
            let value = await lookup(address, requesting)
            guard !Task.isCancelled else { return }
            result = value
            requesting = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .CNContactStoreDidChange)) { _ in
            if !requesting { revision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !requesting { revision += 1 }
        }
    }

    private func fields(_ card: PhonebookContact) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !card.name.isEmpty { Text(card.name).fontWeight(.medium) }
            if !card.jobTitle.isEmpty { Text(card.jobTitle) }
            if !card.organization.isEmpty && card.organization != card.name { Text(card.organization) }
            if card.name.isEmpty && card.organization.isEmpty && card.jobTitle.isEmpty { Text("Saved contact") }
        }.font(.callout).textSelection(.enabled)
    }
}
