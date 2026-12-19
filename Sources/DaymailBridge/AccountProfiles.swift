import Foundation
import MailIntelligence
import MailStore

public typealias AccountProfileKind = MailPatternKind
public typealias AccountProfileProposal = ProfileProposal

public struct ProfileCoverage: Sendable {
  public init() {}
  public fileprivate(set) var candidates = 0, scanned = 0, uncached = 0, excluded = 0
  public fileprivate(set) var duplicates = 0, clipped = 0, eligible = 0, represented = 0
  public fileprivate(set) var aliases = 0
}

/// A single-use preview, bound to the exact account, digest and provider reviewed in Settings.
@MainActor
public final class ProfileRun {
  fileprivate let account: AccountSettings
  fileprivate let digest: ProfileDigest
  fileprivate let settings: AISettings
  fileprivate weak var client: MailClient?
  fileprivate var consumed = false
  public let usage: String
  public var dataPreview: String { digest.input }
  public var local: Bool { settings.mode == .localOnly }
  public func failureMessage(_ error: Error) -> String {
    if let issue = error as? IntelligenceError {
      switch issue {
      case .invalid: return "The model returned an incomplete or invalid profile. Review the counts and try again."
      case .permissionChanged: return "Account or provider settings changed. Close this wizard and start again."
      default: return issue.localizedDescription
      }
    }
    if let issue = error as? CodexCLIError { return issue.localizedDescription }
    return "Could not finish the analysis with \(recipient). Check availability and try again."
  }
  public var recipient: String {
    switch settings.mode {
    case .localOnly: "Local model on this Mac"
    case .codex: "OpenAI via Codex CLI (ChatGPT)"
    case .hybrid: "OpenAI API · " + settings.cloudModel
    }
  }

  fileprivate init(client: MailClient, account: AccountSettings, digest: ProfileDigest, settings: AISettings) throws {
    self.client = client
    self.account = account
    self.digest = digest
    self.settings = settings
    usage = try digest.estimatedUsage(settings: settings)
  }
}

public struct AccountProfileScan: Sendable {
  fileprivate let client: MailClient
  fileprivate let account: AccountSettings
  fileprivate let digest: ProfileDigest?
  public let coverage: ProfileCoverage
  public var canAnalyze: Bool { digest != nil }

  @MainActor public func preview(local: Bool) throws -> ProfileRun {
    guard client.accounts[account.id]?.settings == account else { throw IntelligenceError.permissionChanged }
    guard let digest else { throw IntelligenceError.noEvidence }
    var settings = client.aiSettings(for: [account.id])
    if local { settings.mode = .localOnly }
    else if settings.mode == .localOnly { throw IntelligenceError.permissionChanged }
    return try ProfileRun(client: client, account: account, digest: digest, settings: settings)
  }
}

extension MailClient {
  public func scanProfile(accountID: String, kind: AccountProfileKind, years: Int,
                          progress: @escaping @MainActor @Sendable (ProfileCoverage) -> Void) async throws -> AccountProfileScan {
    guard let account = accounts[accountID]?.settings, let id = UUID(uuidString: accountID),
          let repository, [1, 3, 5, 10].contains(years) else { throw IntelligenceError.permissionChanged }
    let now = Date()
    guard let since = Calendar(identifier: .gregorian).date(byAdding: .year, value: -years, to: now)
    else { throw IntelligenceError.invalid }
    let sent = kind == .writing
    var addresses = Set<String>()
    if sent, let primary = AnnoyanceRule.senderAddress(account.address) {
      addresses.insert(primary)
      if let linked = account.appleMailAccountID, let choices = try? await environment.appleMailAccounts(),
         let choice = choices.first(where: { $0.id == linked }) {
        let verified = Set(choice.addresses.compactMap(AnnoyanceRule.senderAddress))
        if verified.contains(primary) { addresses.formUnion(verified) }
      }
    }
    try Task.checkCancellation()
    let scan = try await repository.profileScan(account: id, since: since, through: now, sent: sent)
    let roles = roles[accountID] ?? [:]
    let (coverage, digest) = try await Self.reduceProfile(repository: repository, scan: scan,
      account: account, kind: kind, addresses: addresses, roles: roles, progress: progress)
    try Task.checkCancellation()
    guard accounts[accountID]?.settings == account else { throw IntelligenceError.permissionChanged }
    return AccountProfileScan(client: self, account: account, digest: digest, coverage: coverage)
  }

  @concurrent private static func reduceProfile(
    repository: any MailRepository, scan: ProfileScan, account: AccountSettings, kind: MailPatternKind,
    addresses: Set<String>, roles: [String: String], progress: @MainActor @Sendable (ProfileCoverage) -> Void
  ) async throws -> (ProfileCoverage, ProfileDigest?) {
    var counts = ProfileCoverage()
    counts.candidates = scan.count
    counts.aliases = max(0, addresses.count - 1)
    var accumulator = ProfileAccumulator(kind: kind)
    var before: Int64?
    // Bound the de-duplication set as well as each SQL page and each text slice.
    while counts.scanned < min(scan.count, 20_000) {
      try Task.checkCancellation()
      let page = try await repository.profilePage(scan, before: before)
      guard let last = page.last else { break }
      before = last.cursor
      for row in page.prefix(min(scan.count, 20_000) - counts.scanned) {
        try Task.checkCancellation()
        counts.scanned += 1
        guard row.complete, !row.text.isEmpty else { counts.uncached += 1; continue }
        if kind == .writing {
          let role = account.sentFolder == row.folder ? "sent" : roles[row.folder] ?? row.folder.lowercased()
          guard role == "sent", row.folder != account.draftsFolder,
                let author = AnnoyanceRule.senderAddress(row.sender), addresses.contains(author),
                row.subject.range(of: #"(?i)^\s*(?:(?:re|aw):\s*)*(?:fwd?|wg|tr)\s*:"#, options: .regularExpression) == nil
          else { counts.excluded += 1; continue }
        }
        let previous = accumulator.used + accumulator.duplicates
        accumulator.add(row.text, signature: account.signature)
        if previous == accumulator.used + accumulator.duplicates { counts.excluded += 1 }
      }
      counts.eligible = accumulator.used
      counts.duplicates = accumulator.duplicates
      counts.clipped = accumulator.clipped
      await progress(counts)
    }
    let digest: ProfileDigest?
    do { digest = try accumulator.finish() }
    catch IntelligenceError.noEvidence { digest = nil }
    counts.represented = digest?.represented ?? 0
    return (counts, digest)
  }

  public func confirmProfile(_ run: ProfileRun) async throws -> AccountProfileProposal {
    guard run.client === self, !run.consumed else { throw IntelligenceError.permissionChanged }
    run.consumed = true
    let account = run.account
    let settings = run.settings
    let current: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self, self.accounts[account.id]?.settings == account else { return false }
      return settings.mode != .hybrid || self.preferences.model == settings.cloudModel
    }
    try Task.checkCancellation()
    guard current() else { throw IntelligenceError.permissionChanged }
    do {
      let proposal = try await intelligence.synthesize(run.digest, settings: settings, apiKey: apiKey(for: settings),
        authorize: authorization([account.id], for: settings, validWhen: current))
      try Task.checkCancellation()
      guard current() else { throw IntelligenceError.permissionChanged }
      if !run.local { try await refreshAI() }
      return proposal
    } catch {
      if !run.local { try? await refreshAI() }
      throw error
    }
  }
}
