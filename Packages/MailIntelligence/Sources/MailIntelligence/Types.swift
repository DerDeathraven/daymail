import Foundation

public enum AIMode: String, Codable, Sendable, CaseIterable { case localOnly, hybrid, codex }
public struct AISettings: Codable, Sendable {
  public var mode: AIMode
  public var monthlyBudgetUSD: Double
  public var cloudModel: String
  public init(
    mode: AIMode = .hybrid, monthlyBudgetUSD: Double = 10, cloudModel: String = "gpt-6.2-sol"
  ) {
    self.mode = mode
    self.monthlyBudgetUSD = monthlyBudgetUSD
    self.cloudModel = cloudModel
  }
}
public struct EvidenceAttachment: Sendable {
  public let mimeType: String
  public let data: Data
  public init(mimeType: String, data: Data) {
    self.mimeType = mimeType
    self.data = data
  }
}
public enum ReplyAuthor: String, Codable, Sendable {
  case owner, correspondent
}

public struct SavedReplyNote: Sendable {
  public enum Kind: String, Codable, Sendable { case messageSummary, conversationSummary, contactInteraction }
  public let kind: Kind
  public let sourceID, text: String
  public let date: Date?
  public let sourceAuthor: ReplyAuthor?

  public init(_ kind: Kind, sourceID: String, text: String, date: Date? = nil, sourceAuthor: ReplyAuthor? = nil) {
    self.kind = kind
    self.sourceID = sourceID
    self.text = text
    self.date = date
    self.sourceAuthor = sourceAuthor
  }
}
public struct MessageEvidence: Sendable {
  public let id, sender, subject, body: String
  public let attachments: [EvidenceAttachment]
  public let incomplete: Bool
  public let securitySignals: [String]
  public let linkHosts: [String]
  public let receivedAt: Date?
  public let hasMailingListHeaders: Bool
  public var replyAuthor: ReplyAuthor?
  public var hasNegativeSecuritySignal: Bool {
    securitySignals.contains(where: TriageResult.isNegativeSecuritySignal)
  }
  public var hasUnresolvedPaymentRequest: Bool {
    FilingEvidence.hasUnresolvedPaymentRequest(subject: subject, body: body)
  }
  public init(
    id: String, sender: String, subject: String, body: String,
    attachments: [EvidenceAttachment] = [], incomplete: Bool = false,
    securitySignals: [String] = [],
    linkHosts: [String] = [], receivedAt: Date? = nil, hasMailingListHeaders: Bool = false,
    replyAuthor: ReplyAuthor? = nil
  ) {
    self.id = id
    self.sender = sender
    self.subject = subject
    self.body = body
    self.attachments = attachments
    self.incomplete = incomplete
    self.securitySignals = securitySignals
    self.linkHosts = linkHosts
    self.receivedAt = receivedAt
    self.hasMailingListHeaders = hasMailingListHeaders
    self.replyAuthor = replyAuthor
  }
}
public enum MailRisk: String, Codable, Sendable, CaseIterable {
  case ordinary, spam, suspicious, scam, unknown
}
public enum MailImportance: String, Codable, Sendable { case low, normal, high, unknown }
public enum AnalysisSource: String, Codable, Sendable { case local, cloud, codex, review }
public struct TriageResult: Codable, Sendable {
  public static let conflictingSecurityReviewReason =
    "Security evidence conflicts with the ordinary-mail assessment."
  public static let incompleteReviewReason = "Some text or attachments could not be fully examined."
  public let version: Int
  public var risk: MailRisk
  public var importance: MailImportance
  public var actionNeeded: Bool
  public var category, explanation: String
  public var reviewReasons: [String]
  public var source: AnalysisSource
  public var evidenceReferences: [String]? = nil
  public var processingComplete: Bool? = nil
  public var retryWhenAvailable: Bool? = nil
  public var retryAfterSeconds: Int? = nil

  var isCompleteOrdinaryAssessment: Bool {
    risk == .ordinary && importance != .unknown && source != .review
      && processingComplete == true && retryWhenAvailable != true
      && category != "Review" && TriageWire.categories.contains(category)
      && !(evidenceReferences ?? []).contains(where: Self.isNegativeSecuritySignal)
  }

  static func isNegativeSecuritySignal(_ reference: String) -> Bool {
    let signal = reference.lowercased()
    return signal.hasSuffix(":fail") || signal.hasSuffix(":mismatch")
  }

  /// The assessment is settled, but the local category alone cannot authorize a folder move.
  public var hasOnlyRoutineFilingHold: Bool {
    isCompleteOrdinaryAssessment && source == .local && !actionNeeded && importance != .high
      && reviewReasons == [FilingEvidence.routineFilingReview]
  }

  public func requiringPaymentReviewIfNeeded(for message: MessageEvidence) -> Self {
    guard risk == .ordinary, !actionNeeded, [.normal, .low].contains(importance),
      !reviewReasons.contains(FilingEvidence.unresolvedPaymentReview),
      message.hasUnresolvedPaymentRequest
    else { return self }
    var checked = self
    checked.reviewReasons.removeAll { $0 == FilingEvidence.routineFilingReview }
    checked.reviewReasons.append(FilingEvidence.unresolvedPaymentReview)
    return checked
  }

  static func review(_ reason: String) -> Self {
    Self(
      version: 1, risk: .unknown, importance: .unknown, actionNeeded: false, category: "Review",
      explanation: reason, reviewReasons: [reason], source: .review)
  }
}
public struct MailAnswer: Codable, Sendable {
  public let text: String
  public let citations: [String]
  public let source: AnalysisSource
  /// Reply diagnostics are shown beside the candidate, never inserted into outgoing mail.
  public var replyNotices: [String]? = nil
  /// A fixed engine-generated failure reason suitable for the local operational log.
  public internal(set) var diagnosticReason: String? = nil
}

public struct ReplyTurn: Codable, Equatable, Sendable {
  public let instruction: String
  public let body: String

  public init(instruction: String, body: String) {
    self.instruction = instruction
    self.body = body
  }
}

struct ReplyContext: Codable, Equatable {
  let draftBody: String
  let turns: [ReplyTurn]
  let instruction: String

  /// Give the most recent proposal the whole reply-output allowance. Older turns share
  /// a smaller budget so refinements and source messages still fit the local model.
  static func bounded(draftBody: String, turns: [ReplyTurn], instruction: String) -> (Self?, shortened: Bool) {
    guard !draftBody.isEmpty || !turns.isEmpty || !instruction.isEmpty else { return (nil, false) }
    let recent = turns.suffix(3)
    var shortened = recent.count < turns.count
    func clip(_ text: String, to limit: Int) -> String {
      let prefix = text.prefix(limit)
      if prefix.endIndex != text.endIndex { shortened = true }
      return String(prefix)
    }
    let history = recent.indices.map { index in
      ReplyTurn(instruction: clip(turns[index].instruction, to: 700),
                body: clip(turns[index].body, to: index == recent.index(before: recent.endIndex) ? 5000 : 700))
    }
    let value = Self(draftBody: clip(draftBody, to: 4000), turns: history, instruction: clip(instruction, to: 1300))
    return (value, shortened)
  }

  func mapText(_ transform: (String) -> String) -> Self {
    Self(draftBody: transform(draftBody),
         turns: turns.map { ReplyTurn(instruction: transform($0.instruction), body: transform($0.body)) },
         instruction: transform(instruction))
  }
}
public struct CloudReceipt: Codable, Identifiable, Sendable {
  public let id: UUID
  public let date: Date
  public let model: String
  /// Exact API body or Codex stdin for the attempted request.
  public let payload: String
  /// Receipts written before Codex support always used the API.
  public var provider: AnalysisSource? = nil
}
public protocol LocalInference: Sendable {
  func generate(instructions: String, input: String, interactive: Bool) async throws -> String
}
public protocol CloudAnalysis: Sendable {
  func respond(to request: SanitizedAnalysisRequest, key: String) async throws -> CloudReply
}
public protocol CodexAnalysis: Sendable {
  /// Invoke the authorization and audit hook once, after preflight and immediately before inference.
  func respond(to request: SanitizedCodexRequest, beforeDispatch: @Sendable () async throws -> Void) async throws -> String
}
public struct CloudReply: Sendable {
  public let output: String
  public let inputTokens, outputTokens: Int
  public init(output: String, inputTokens: Int, outputTokens: Int) {
    self.output = output
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
  }
}
public enum IntelligenceError: LocalizedError {
  case unavailable, busy, integrity, unsafe, invalid, budget, authentication, service,
    unsupportedModel, noEvidence, memoryPressure, permissionChanged, copiedReply
  public var errorDescription: String? {
    switch self {
    case .permissionChanged:
      "Account or cloud settings changed during analysis. The request was held."
    case .memoryPressure:
      "Local background analysis paused under memory pressure. Retry when memory is available."
    case .unavailable: "Install the local model in Settings to analyze mail."
    case .busy: "A model installation or removal is already in progress."
    case .integrity: "The downloaded model did not match its verified revision."
    case .unsafe: "Cloud analysis was held because redaction could not be verified."
    case .invalid: "The analysis did not contain a valid supported result."
    case .copiedReply: "The suggestion repeated the incoming message. Tell the assistant what you want to say and try again."
    case .budget: "The monthly AI spending limit has been reached."
    case .authentication: "Set an OpenAI API key in Settings to use cloud escalation."
    case .service: "The cloud analysis did not complete."
    case .unsupportedModel: "Choose a cloud model with a configured price limit."
    case .noEvidence: "No matching messages were available to answer this question."
    }
  }
}
