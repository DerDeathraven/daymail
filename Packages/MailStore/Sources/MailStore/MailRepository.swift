import Foundation

/// Storage contract for the mail service. The adapter serializes metadata, content,
/// full-text queries, triage state and the durable action journal.
public protocol MailRepository: Actor {
  func profileIndexBatch(limit: Int) throws -> [ProfileIndexWork]
  func finishProfileIndex(_ work: ProfileIndexWork, participants: [ProfileParticipant]) throws -> Bool
  func nextProfileSummary(now: Date, cachedOnly: Bool) throws -> ProfileSummaryWork?
  func finishProfileSummary(_ work: ProfileSummaryWork, summary: String) throws -> Bool
  func deferProfileSummary(_ work: ProfileSummaryWork, until: Date) throws
  func refreshProfileStatistics(now: Date) throws -> Bool
  func profileParticipants(messageID: String) throws -> [ProfileParticipant]
  func contactProfile(account: UUID, address: String, messageID: String?, before: Date?,
                      limit: Int) throws -> StoredContactProfile?
  func annoyanceRules() throws -> [AnnoyanceRule]
  func addAnnoyanceRule(_ rule: AnnoyanceRule) throws
  func addAnnoyanceRule(_ rule: AnnoyanceRule, recording change: JournalChange) throws
  func removeAnnoyanceRule(_ id: String) throws
  func commit(_ changes: [JournalChange]) throws
  func put<T: Encodable & Sendable>(_ value: T, bucket: String, key: String) throws
  func value<T: Decodable & Sendable>(_ type: T.Type, bucket: String, key: String) throws -> T?
  func values<T: Decodable & Sendable>(_ type: T.Type, bucket: String) throws -> [T]
  func remove(bucket: String, key: String) throws
  @discardableResult func upsert(_ record: IndexedMessage, body: Data?, text: String) throws
    -> String
  func body(_ id: String) throws -> Data?
  func message(_ id: String) throws -> IndexedMessage?
  func byLocation(_ l: MailLocation) throws -> IndexedMessage?
  func forgetMessage(_ id: String, at location: MailLocation) throws
  func updateFlags(_ id: String, read: Bool?, flagged: Bool?) throws
  func relocate(_ id: String, from: MailLocation, to: MailLocation, archiveExcluded: Bool) throws
  func setArchiveExcluded(_ excluded: Bool, account: UUID, folder: String) throws
  func reconcile(account: UUID, folder: String, validity: UInt32, uids: Set<UInt32>) throws -> Set<
    UInt32
  >
  func missingBodies(account: UUID, folder: String, since: Int64, historical: Bool?, limit: Int) throws -> [UInt32]
  func removeFolder(account: UUID, folder: String) throws
  func forgetAccount(_ id: UUID) throws
  func analyze(_ id: String, result: Data, attention: Bool, review: Bool, riskBand: RiskBand?,
               smartTags: [SmartTag], revision: String?) throws
  func finishAnalysis(_ row: IndexedMessage, result: Data, attention: Bool, review: Bool,
                      riskBand: RiskBand?, smartTags: [SmartTag], revision: String?, archive: Bool) throws -> Bool
  func correctAssessment(_ row: IndexedMessage, result: Data, attention: Bool, review: Bool,
                         riskBand: RiskBand?, smartTags: [SmartTag]) throws -> Bool
  func backfillTags(_ id: String, previousAnalysis: Data?, tags: [SmartTag]) throws
  func cachedTagBackfillBatch(limit: Int) throws -> [IndexedMessage]
  @discardableResult func finishCachedTagBackfill(_ row: IndexedMessage, tags: [SmartTag]?) throws -> Bool
  func archiveCandidates(limit: Int) throws -> [IndexedMessage]
  func archiveCandidates(currentRevision: String, account: UUID?, limit: Int, cachedOnly: Bool) throws -> [IndexedMessage]
  func deferArchive(_ id: String, until: Date) throws
  func deferAnalysis(_ row: IndexedMessage, until: Date,
                     provisional: (result: Data, attention: Bool, review: Bool, riskBand: RiskBand?)?) throws -> Bool
  func riskBackfillBatch(limit: Int) throws -> [IndexedMessage]
  func backfillRisk(_ id: String, previousAnalysis: Data?, result: Data?, attention: Bool,
                    review: Bool, riskBand: RiskBand?) throws
  func queueAnalysis(_ id: String) throws
  func nextAnalysis() throws -> IndexedMessage?
  func nextAnalysis(historical: Bool) throws -> IndexedMessage?
  func nextRequestedAnalysis() throws -> IndexedMessage?
  func thread(_ message: IndexedMessage) throws -> [IndexedMessage]
  func conversationMembers(_ anchor: IndexedMessage) throws -> [IndexedMessage]
  func conversationPage(filter: MailFilter, search: String, limit: Int, offset: Int,
                        risk: RiskBand?, sort: MailListOrder, serverMatches: [MailFolderMatch]) throws -> [IndexedMessage]
  func setConversationFolderRole(account: UUID, folder: String, sent: Bool, draft: Bool) throws
  func enrichConversationHeaders(_ id: String, at: MailLocation, references: [String], draftFlag: Bool?) throws
  func page(filter: MailFilter, search: String, limit: Int, offset: Int,
            risk: RiskBand?, sort: MailListOrder, matching: MailUIDMatch?) throws -> [IndexedMessage]
  func uncachedSearchUIDs(account: UUID, folder: String, matching: MailUIDMatch, limit: Int) throws -> [UInt32]
}

extension MailRepository {
  public func enrichConversationHeaders(_ id: String, at location: MailLocation, references: [String]) throws {
    try enrichConversationHeaders(id, at: location, references: references, draftFlag: nil)
  }
  public func conversationPage(filter: MailFilter, search: String = "", limit: Int = 100, offset: Int = 0,
                               risk: RiskBand? = nil, sort: MailListOrder = .newest,
                               serverMatches: [MailFolderMatch] = []) throws -> [IndexedMessage] {
    try conversationPage(filter: filter, search: search, limit: limit, offset: offset,
                         risk: risk, sort: sort, serverMatches: serverMatches)
  }
  public func archiveCandidates(currentRevision: String, limit: Int, cachedOnly: Bool) throws -> [IndexedMessage] {
    try archiveCandidates(currentRevision: currentRevision, account: nil, limit: limit, cachedOnly: cachedOnly)
  }
  public func archiveCandidates(currentRevision: String, limit: Int) throws -> [IndexedMessage] {
    try archiveCandidates(currentRevision: currentRevision, limit: limit, cachedOnly: false)
  }

  public func finishArchiveAnalysis(_ row: IndexedMessage, result: Data, attention: Bool, review: Bool,
                                    riskBand: RiskBand?, smartTags: [SmartTag], revision: String) throws -> Bool {
    try finishAnalysis(row, result: result, attention: attention, review: review,
                       riskBand: riskBand, smartTags: smartTags, revision: revision, archive: true)
  }

  public func missingBodies(account: UUID, folder: String, since: Int64, historical: Bool? = nil) throws -> [UInt32] {
    try missingBodies(account: account, folder: folder, since: since, historical: historical, limit: .max)
  }

  public func relocate(_ id: String, from: MailLocation, to: MailLocation) throws {
    try relocate(id, from: from, to: to, archiveExcluded: false)
  }

  public func analyze(_ id: String, result: Data, attention: Bool, review: Bool) throws {
    try analyze(id, result: result, attention: attention, review: review, riskBand: nil)
  }

  public func analyze(_ id: String, result: Data, attention: Bool, review: Bool, riskBand: RiskBand?) throws {
    try analyze(id, result: result, attention: attention, review: review, riskBand: riskBand, smartTags: [])
  }

  public func analyze(_ id: String, result: Data, attention: Bool, review: Bool, riskBand: RiskBand?,
                      smartTags: [SmartTag]) throws {
    try analyze(id, result: result, attention: attention, review: review,
                riskBand: riskBand, smartTags: smartTags, revision: nil)
  }

  public func page(filter: MailFilter, search: String = "", limit: Int = 100, offset: Int = 0,
                   risk: RiskBand? = nil, sort: MailListOrder = .newest, matching: MailUIDMatch? = nil) throws
    -> [IndexedMessage]
  {
    try page(filter: filter, search: search, limit: limit, offset: offset, risk: risk, sort: sort, matching: matching)
  }
}
