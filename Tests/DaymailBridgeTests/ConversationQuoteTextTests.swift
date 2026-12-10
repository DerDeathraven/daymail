import XCTest
import DaymailBridge

final class ConversationQuoteTextTests: XCTestCase {
    func testTopPostedReplyFoldsNestedHistoryAndKeepsSignature() {
        let current = "Tuesday works.\n\nBest,\nAlex"
        let body = current + "\n\nOn Dec 9, Casey wrote:\n> Is Tuesday good?\n>\n>> I am free next week."
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: body), current)
    }

    func testWrappedAttributionWithCRLFPreservesInlineAndBottomAnswers() {
        let body = ["On Thu, 10 Dec 2026, Casey", "<casey@example.test> wrote:", "",
                    "> Which office?", "", "The north office.", "", "> What time?", "After lunch."]
            .joined(separator: "\r\n")
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: body), "The north office.\n\nAfter lunch.")
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: "> Lunch?\n\nYes please."), "Yes please.")
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: "> Which day?\nTuesday.\n> Time?\nAt noon."),
                       "Tuesday.\n\nAt noon.")
    }

    func testFlattenedAppleMailQuoteRequiresTheWholeEarlierSnippetAndKeepsPostscript() {
        let prefix = "Tuesday works.\n\nOn Dec 9, Casey wrote:\n\n"
        let prior = "Is Tuesday\n    a good day?"
        let snippet = "Is Tuesday a good day?"
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: prefix + prior, earlierSnippet: snippet),
                       "Tuesday works.")
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: prefix + prior + "\n\nP.S. Bring the draft.", earlierSnippet: snippet),
                       "Tuesday works.\n\nP.S. Bring the draft.")
        XCTAssertNil(ConversationQuoteText.foldingHistory(in: prefix + prior, earlierSnippet: "Is Friday a good day?"))
        XCTAssertNil(ConversationQuoteText.foldingHistory(in: prefix + prior + " And something else.", earlierSnippet: snippet))
        let cropped = String(repeating: "a", count: 200)
        XCTAssertNil(ConversationQuoteText.foldingHistory(in: prefix + cropped + "\nUnknown end.", earlierSnippet: cropped))
    }

    func testGermanAttributionAndSeparateUnattributedQuotedTail() {
        let body = "Danke.\n\nAm 10.12.2026 um 08:15 schrieb Alex:\n>Hier ist der Entwurf."
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: body), "Danke.")
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: "Thanks!\n\n> See attached."), "Thanks!")
    }

    func testRecognizesOutlookHeaderAndOriginalMessageDivider() {
        let header = "Von: Alex\nGesendet: Donnerstag\nAn: Casey\nBetreff: Termin\n\nIch bin dabei."
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: "Vielen Dank.\n\n_________\n" + header),
                       "Vielen Dank.")
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: "Confirmed.\n\n-----Original Message-----\nEarlier note"),
                       "Confirmed.")
        XCTAssertNil(ConversationQuoteText.foldingHistory(in: "From: Alex\nSubject: A topic\nCurrent text"))
    }

    func testOutlookHeadersAndDividersPreserveNewTextAfterKnownHistory() {
        let header = "From: Alex\nSent: Thursday\nTo: Casey\nSubject: Date\n\n"
        let divider = "-----Original Message-----\n"
        for marker in [header, divider, divider + "\n" + header] {
            let body = "Confirmed.\n\n" + marker + "How about\nTuesday?\n\nP.S. Bring the agenda."
            XCTAssertEqual(ConversationQuoteText.foldingHistory(in: body, earlierSnippet: "How about Tuesday?"),
                           "Confirmed.\n\nP.S. Bring the agenda.")
        }
    }

    func testComparisonsInInlineAnswerRemainVisible() {
        let body = "On Dec 9, Alex wrote:\n> Expected count?\n>10 requests.\n> Pass threshold?\n>=80%."
        XCTAssertEqual(ConversationQuoteText.foldingHistory(in: body), ">10 requests.\n\n>=80%.")
    }

    func testKeepsForwardedMessagesAndAmbiguousQuotations() {
        let forwarded = "For review.\n\n---------- Forwarded message ---------\nFrom: Alex\nDate: Thursday\nSubject: Note\n> Evidence"
        for body in [forwarded, "On Dec 9, Casey wrote:\n> Prior note",
                     "Use this example:\n\n> Sample quotation", "One threshold is\n>10",
                     "On Monday Alex wrote:\nA note without quotation marks.\nMy answer."] {
            XCTAssertNil(ConversationQuoteText.foldingHistory(in: body), body)
        }
        XCTAssertTrue(ConversationQuoteText.isForward(subject: " WG : Termin"))
        XCTAssertTrue(ConversationQuoteText.isForward(subject: "Fwd: Notes"))
        XCTAssertTrue(ConversationQuoteText.isForward(subject: "FW: Notes"))
        XCTAssertFalse(ConversationQuoteText.isForward(subject: "Re: Fwd: Notes"))
    }
}
