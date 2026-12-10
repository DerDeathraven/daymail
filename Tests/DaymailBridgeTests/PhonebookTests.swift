import Contacts
import Testing
@testable import DaymailBridge

private actor FixturePhonebook: PhonebookStore {
  var status: CNAuthorizationStatus
  let promptDecision: CNAuthorizationStatus
  let candidates: [PhonebookCandidate]
  private(set) var requests = 0
  private(set) var searches: [String] = []

  init(_ status: CNAuthorizationStatus, promptDecision: CNAuthorizationStatus = .authorized,
       candidates: [PhonebookCandidate] = []) {
    self.status = status
    self.promptDecision = promptDecision
    self.candidates = candidates
  }

  func setStatus(_ status: CNAuthorizationStatus) { self.status = status }
  func authorization() -> CNAuthorizationStatus { status }

  func requestAccess() throws {
    requests += 1
    status = promptDecision
    if status == .denied { throw CNError(.authorizationDenied) }
  }

  func contacts(matching address: String) -> [PhonebookCandidate] {
    searches.append(address)
    return candidates
  }
}

private let savedRecruiter = PhonebookContact(name: "Maya Reed", jobTitle: "Recruiter", organization: "Example Studio")
private let recruiterCard = PhonebookCandidate(emails: ["RECRUITER@example.com"], contact: savedRecruiter)

@Test func phonebookLooksUpOnlyTheSelectedMailboxAfterAnExplicitRequest() async {
  let unrelated = PhonebookCandidate(emails: ["recruiter+jobs@example.com"], contact: savedRecruiter)
  let store = FixturePhonebook(.notDetermined, candidates: [unrelated, recruiterCard])
  let book = Phonebook(store: store)
  #expect(await book.lookup("malformed", requestAccess: true) == .noMatch)
  #expect(await book.lookup("Recruiter <recruiter@example.com>") == .notRequested)
  #expect(await store.requests == 0)
  #expect(await store.searches.isEmpty)
  #expect(await book.lookup("Recruiter <RECRUITER@example.com>", requestAccess: true) == .match(savedRecruiter))
  #expect(await store.requests == 1)
  #expect(await store.searches == ["recruiter@example.com"])
  #expect(await book.lookup("another@example.com") == .noMatch)
  await store.setStatus(.denied)
  #expect(await book.lookup("recruiter@example.com") == .denied)
  #expect(await store.searches == ["recruiter@example.com", "another@example.com"])
}

@Test func phonebookHonorsBlockedAccessAndDoesNotRepeatDeniedPrompts() async {
  let store = FixturePhonebook(.notDetermined, promptDecision: .denied, candidates: [recruiterCard])
  let book = Phonebook(store: store)
  #expect(await book.lookup("recruiter@example.com", requestAccess: true) == .denied)
  #expect(await book.lookup("recruiter@example.com", requestAccess: true) == .denied)
  await store.setStatus(.restricted)
  #expect(await book.lookup("recruiter@example.com", requestAccess: true) == .restricted)
  #expect(await store.requests == 1)
  #expect(await store.searches.isEmpty)
}

@Test func phonebookWithholdsDetailsWhenTwoCardsShareAnEmail() async {
  let other = PhonebookCandidate(emails: ["recruiter@example.com"],
                                contact: PhonebookContact(name: "Ali", jobTitle: "", organization: ""))
  let store = FixturePhonebook(.authorized, candidates: [recruiterCard, other])
  #expect(await Phonebook(store: store).lookup("recruiter@example.com") == .ambiguous)
  #expect(await store.requests == 0)
}
