import Foundation

public enum AuthoredMailText {
  private static let quoted = try! NSRegularExpression(
    pattern:
      #"(?im)^\s*(?:>|-{2,}\s*(?:original message|ursprüngliche nachricht|forwarded message|weitergeleitete nachricht)|begin forwarded message:|anfang der weitergeleiteten nachricht:|on [^\n]{1,250} wrote:|am [^\n]{1,250} schrieb\b|(?:from|von):\s+[^\n]+\n(?:sent|gesendet|date|datum):)"#
  )
  private static let replyOrForward = try! NSRegularExpression(
    pattern: #"(?i)^\s*(?:fw|fwd|wg|re|aw)\s*:"#)

  public static func beforeQuotation(in text: String) -> Substring {
    let found = quoted.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    let start = found.flatMap { Range($0.range, in: text)?.lowerBound } ?? text.endIndex
    return text[..<start]
  }

  public static func isReplyOrForward(_ subject: String) -> Bool {
    replyOrForward.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject))
      != nil
  }

  /// Remove a conventional quoted tail when there is original prose above it. Keep
  /// inline answers, forwards without quote markers, and messages made entirely of quotes.
  static func removingQuotedTail(in text: String) -> String {
    let authored = beforeQuotation(in: text)
    guard authored.endIndex < text.endIndex,
          !authored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
    let tail = text[authored.endIndex...].split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    func quotedLine(_ line: String) -> Bool {
      line == ">" || line.hasPrefix("> ") || line.hasPrefix(">>")
    }
    // The attribution ("On … wrote:") can precede the quote block.
    let block = tail.dropFirst(tail.first?.hasPrefix(">") == true ? 0 : 1)
    guard !block.isEmpty, block.allSatisfy(quotedLine) else { return text }
    return authored.trimmingCharacters(in: .newlines)
  }

  static func copiesIncomingReply(_ reply: String, target: MessageEvidence, ownerDraft: String?) -> Bool {
    guard target.replyAuthor != .owner, reply.count >= 40 else { return false }
    func words(_ text: String) -> [Substring] {
      text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }
    let proposal = words(reply)
    // Allow brief acknowledgements and incidental shared phrases. Ignore punctuation,
    // rewrapping and small changes to the greeting or sign-off around a copied passage.
    let window = max(8, (proposal.count * 4 + 4) / 5)
    guard proposal.count >= window else { return false }
    let source = beforeQuotation(in: String(target.body.prefix(12_000)))
    let incoming = " " + words(String(source)).joined(separator: " ") + " "
    let draft = " " + words(ownerDraft ?? "").joined(separator: " ") + " "
    for start in 0...(proposal.count - window) {
      let phrase = " " + proposal[start..<(start + window)].joined(separator: " ") + " "
      if incoming.contains(phrase), !draft.contains(phrase) { return true }
    }
    return false
  }
}
