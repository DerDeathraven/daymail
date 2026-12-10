import Contacts
import Foundation
import MailStore

public struct PhonebookContact: Equatable, Sendable {
  public let name, jobTitle, organization: String

  public init(name: String, jobTitle: String, organization: String) {
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.jobTitle = jobTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    self.organization = organization.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

public enum PhonebookResult: Equatable, Sendable {
  case notRequested, denied, restricted, noMatch, ambiguous, unavailable
  case match(PhonebookContact)
}

struct PhonebookCandidate: Sendable {
  let emails: [String]
  let contact: PhonebookContact
}

protocol PhonebookStore: Sendable {
  func authorization() async -> CNAuthorizationStatus
  func requestAccess() async throws
  func contacts(matching address: String) async throws -> [PhonebookCandidate]
}

public struct Phonebook: Sendable {
  public static let shared = Phonebook(store: SystemPhonebookStore())
  let store: any PhonebookStore

  public func lookup(_ address: String, requestAccess: Bool = false) async -> PhonebookResult {
    guard let mailbox = AnnoyanceRule.senderAddress(address) else { return .noMatch }
    var status = await store.authorization()
    if status == .notDetermined && requestAccess {
      do {
        try await store.requestAccess()
      } catch {
        // Denying the prompt can produce an error as well as a status change.
        let current = await store.authorization()
        return permissionResult(current) ?? .unavailable
      }
      status = await store.authorization()
    }
    if let permission = permissionResult(status) { return permission }
    guard !Task.isCancelled else { return .unavailable }
    do {
      let candidates = try await store.contacts(matching: mailbox)
      let matches = candidates.filter { candidate in
        candidate.emails.contains { AnnoyanceRule.senderAddress($0) == mailbox }
      }
      guard matches.count == 1, let match = matches.first else {
        return matches.isEmpty ? .noMatch : .ambiguous
      }
      return .match(match.contact)
    } catch {
      return await permissionResult(store.authorization()) ?? .unavailable
    }
  }

  private func permissionResult(_ status: CNAuthorizationStatus) -> PhonebookResult? {
    switch status {
    case .notDetermined: .notRequested
    case .denied: .denied
    case .restricted: .restricted
    case .authorized: nil
    #if os(iOS)
    case .limited: nil
    #endif
    @unknown default: .restricted
    }
  }
}

private actor SystemPhonebookStore: PhonebookStore {
  private lazy var store = CNContactStore()

  func authorization() -> CNAuthorizationStatus {
    CNContactStore.authorizationStatus(for: .contacts)
  }

  func requestAccess() async throws {
    _ = try await store.requestAccess(for: .contacts)
  }

  func contacts(matching address: String) throws -> [PhonebookCandidate] {
    let predicate = CNContact.predicateForContacts(matchingEmailAddress: address)
    let keys: [CNKeyDescriptor] = [
      CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
      CNContactEmailAddressesKey as CNKeyDescriptor,
      CNContactJobTitleKey as CNKeyDescriptor,
      CNContactOrganizationNameKey as CNKeyDescriptor
    ]
    return try store.unifiedContacts(matching: predicate, keysToFetch: keys).map { contact in
      PhonebookCandidate(
        emails: contact.emailAddresses.map { $0.value as String },
        contact: PhonebookContact(name: CNContactFormatter.string(from: contact, style: .fullName) ?? "",
                                  jobTitle: contact.jobTitle, organization: contact.organizationName))
    }
  }
}
