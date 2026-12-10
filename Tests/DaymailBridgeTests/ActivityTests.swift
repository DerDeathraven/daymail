import Combine
import Foundation
import Testing
@testable import DaymailBridge

@MainActor @Test
func activityUpdatesPublishOneOrderedHistoryWithoutDuplicatingRevisedMoves() {
  let client = MailClient(directory: FileManager.default.temporaryDirectory)
  var recent = AuditItem()
  recent.date = Date(timeIntervalSince1970: 20)
  var earlier = AuditItem()
  earlier.date = Date(timeIntervalSince1970: 10)
  var publications = 0
  let observer = client.objectWillChange.sink { publications += 1 }
  defer { observer.cancel() }

  client.recordActivity(FilingEvent(display: recent))
  client.recordActivity(FilingEvent(display: earlier))
  #expect(client.state.activity == [recent, earlier])
  earlier.date = Date(timeIntervalSince1970: 30)
  earlier.canUndo = true
  client.recordActivity(FilingEvent(display: earlier))
  #expect(client.state.activity == [earlier, recent])
  #expect(client.events[earlier.id]?.display == earlier)
  #expect(publications == 3)
}
