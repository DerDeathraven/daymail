import Foundation
import MailIntelligence
import MailStore
import MailTransportKit

public typealias MailDiagnosticEntry = DiagnosticEntry

extension MailClient {
  public func recordReplyTimeout(messageID: String, accountID: String) {
    diagnose("Reply timed out", "Composer stopped waiting for generation", account: accountID, item: messageID, failed: true)
  }

  public nonisolated func flushDiagnostics() { diagnostics.flush() }

  public func recentDiagnostics(errorsOnly: Bool = false, limit: Int? = nil) async throws -> [MailDiagnosticEntry] {
    try await diagnostics.recent(errorsOnly: errorsOnly, limit: limit)
  }

  /// Callers supply fixed event names and operational metadata only. Never pass mail, provider
  /// responses, account names, folder names, user input, or localized error strings as detail.
  func diagnose(_ event: StaticString, _ detail: String = "", account: String? = nil,
                item: String? = nil, error: Error? = nil, failed: Bool = false) {
    var fields = [String]()
    if let account, let uuid = UUID(uuidString: account) { fields.append("account=\(uuid.uuidString.prefix(8))") }
    if let item, let uuid = UUID(uuidString: item) { fields.append("item=\(uuid.uuidString.prefix(8))") }
    if !detail.isEmpty { fields.append(detail) }
    if let error { fields.append(Self.diagnosticReason(error)) }
    let level = error is CancellationError ? "Cancelled" : (failed || error != nil ? "Error" : "Info")
    diagnostics.record(source: isAlertWorker ? "Mail worker" : "Daymail", level: level,
                       event: event.description, detail: fields.joined(separator: " · "))
  }

  private static func diagnosticReason(_ error: Error) -> String {
    // These error enums construct their own descriptions without mail or remote response text.
    switch error {
    case let known as MailTransportError: return known.localizedDescription
    case let known as AppleMailAutomationError: return known.localizedDescription
    case let known as OneClickError: return known.localizedDescription
    case let known as MailSubmissionError: return known.localizedDescription
    case let known as IntelligenceError: return known.localizedDescription
    case let known as CodexCLIError: return known.localizedDescription
    case is CancellationError: return "Cancelled"
    default:
      let ns = error as NSError
      let domain = [NSURLErrorDomain, NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain].contains(ns.domain)
        ? ns.domain : String(describing: type(of: error))
      return "\(domain) (\(ns.code))"
    }
  }
}

extension ClientAction {
  var diagnosticEvent: StaticString {
    switch self {
    case .start: "Mailbox startup"
    case .dismissWelcome: "Welcome settings"
    case .synchronize: "Get Mail"
    case .searchServer: "Server search"
    case .discoverAppleMailAccounts, .connectAppleMailAccount: "Apple Mail connection"
    case .list: "Mailbox list"
    case .open: "Open message"
    case .saveAccount, .removeAccount: "Account settings"
    case .editServerDraft, .saveDraft, .discardDraft, .returnToDraft: "Draft"
    case .send: "Queue message"
    case .read, .flag: "Message flags"
    case .move, .undo: "Move message"
    case .retryAnalysis, .correct, .reviewPrediction: "Triage"
    case .prioritizeThreadSummaries, .summarize: "Summarize"
    case .ask: "Mailbox question"
    case .saveRule, .removeRule: "Filing rule"
    case .addAnnoyanceRule, .removeAnnoyanceRule: "Annoyance List"
    case .unsubscribe, .finishUnsubscribe: "Unsubscribe"
    case .createFolder: "Create folder"
    case .setCloud, .clearPayloads: "Cloud settings"
    case .installModel, .removeModel: "Local model"
    }
  }
}
