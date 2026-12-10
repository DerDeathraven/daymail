import Foundation

/// Folds recognizable quoted correspondence for display in a conversation.
public enum ConversationQuoteText {
    public static func isForward(subject: String) -> Bool {
        guard let colon = subject.firstIndex(of: ":") else { return false }
        let prefix = subject[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["fwd", "fw", "wg"].contains(prefix)
    }

    public static func foldingHistory(in text: String, earlierSnippet: String = "") -> String? {
        foldingHistory(in: text, earlierSnippet: earlierSnippet, forRecap: false)
    }

    /// An excerpt can be empty when the message consists only of quoted correspondence.
    static func authoredExcerpt(in text: String) -> String {
        foldingHistory(in: text, earlierSnippet: "", forRecap: true) ?? text
    }

    private static func foldingHistory(in text: String, earlierSnippet: String, forRecap: Bool) -> String? {
        guard text.utf8.count <= 1_048_576,
              text.contains(">") || text.contains(":") || text.contains("-----") else { return nil }
        let lines = text.split(maxSplits: 16_384, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count <= 16_384 else { return nil }
        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        // The store indexes the first 200 characters. Only a shorter snippet identifies a known ending.
        let earlierWords = earlierSnippet.prefix(200).count < 200 ? earlierSnippet.split(whereSeparator: \.isWhitespace) : []
        let startsWithQuotation = trimmed.first(where: { !$0.isEmpty }).map { isQuoted($0, attributed: false) } ?? false
        var kept: [Substring] = []
        var folded = false
        var inAttributedReply = false
        var introducesExample = false
        var index = 0
        func fold(endingBefore end: Int) {
            folded = true
            index = end
            while index < lines.count, trimmed[index].isEmpty { index += 1 }
            if let last = kept.last, !last.allSatisfy(\.isWhitespace), index < lines.count { kept.append("") }
        }

        while index < lines.count {
            let line = trimmed[index]
            // A forward is part of the author's contribution, even when it contains its own headers and quotes.
            if isForwardBoundary(line) {
                if forRecap { folded = true } else { kept.append(contentsOf: lines[index...]) }
                break
            }
            if let oldBody = outlookBodyStart(at: index, lines: trimmed) {
                if let last = kept.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) {
                    let divider = kept[last].trimmingCharacters(in: .whitespaces)
                    if divider.hasPrefix("_____"), divider.allSatisfy({ $0 == "_" }) {
                        kept.removeSubrange(last...)
                    }
                }
                if let end = endOfMatchingSnippet(start: oldBody, lines: trimmed, words: earlierWords) {
                    fold(endingBefore: end)
                    continue
                }
                folded = true
                break
            }
            if let firstQuote = lineAfterAttribution(at: index, lines: trimmed) {
                if firstQuote < lines.count, isQuoted(trimmed[firstQuote], attributed: true) {
                    inAttributedReply = true
                    index = firstQuote
                    continue
                }
                if let end = endOfMatchingSnippet(start: firstQuote, lines: trimmed, words: earlierWords) {
                    fold(endingBefore: end)
                    continue
                }
                // A flattened or truncated quote has no reliable ending for a short preview.
                if forRecap {
                    folded = true
                    break
                }
            }
            if isQuoted(line, attributed: inAttributedReply) {
                var end = index + 1
                while end < lines.count, isQuoted(trimmed[end], attributed: inAttributedReply) { end += 1 }
                // Leave a quoted example embedded in ordinary prose alone. Real reply attributions can
                // introduce several quoted blocks with the author's inline answers between them.
                let besideParagraphBreak = index == 0 || trimmed[index - 1].isEmpty ||
                    end == lines.count || trimmed[end].isEmpty
                if inAttributedReply || startsWithQuotation || (besideParagraphBreak && !introducesExample) {
                    fold(endingBefore: end)
                } else {
                    kept.append(contentsOf: lines[index..<end])
                    index = end
                }
                continue
            }
            kept.append(lines[index])
            if !line.isEmpty { introducesExample = line.hasSuffix(":") }
            index += 1
        }

        guard folded else { return nil }
        guard let first = kept.firstIndex(where: { !$0.allSatisfy(\.isWhitespace) }),
              let last = kept.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) else { return forRecap ? "" : nil }
        return kept[first...last].joined(separator: "\n")
    }

    private static func isQuoted(_ line: String, attributed: Bool) -> Bool {
        guard line.first == ">" else { return false }
        guard let next = line.dropFirst().first else { return true }
        return next == ">" || next.isWhitespace || (attributed && next.isLetter)
    }

    private static func lineAfterAttribution(at index: Int, lines: [String]) -> Int? {
        let first = lines[index]
        guard first.utf8.count <= 512,
              first.lowercased().hasPrefix("on ") || first.lowercased().hasPrefix("am ") else { return nil }
        var attribution = ""
        for end in index..<min(index + 3, lines.count) {
            guard !lines[end].isEmpty, lines[end].utf8.count <= 512 else { break }
            if end > index { attribution += " " }
            attribution += lines[end].lowercased()
            guard attribution.hasSuffix(":") else { continue }
            let matches = attribution.hasPrefix("on ") ? attribution.hasSuffix(" wrote:") :
                (attribution.contains(" schrieb ") || attribution.hasSuffix(" schrieb:"))
            guard matches else { break }
            var next = end + 1
            while next < lines.count, lines[next].isEmpty { next += 1 }
            return next
        }
        return nil
    }

    /// Converting HTML to plain text can erase quote prefixes. Match only whole lines against
    /// an entire older snippet so a new inline answer or postscript remains visible.
    private static func endOfMatchingSnippet(start: Int, lines: [String], words: [Substring]) -> Int? {
        guard !words.isEmpty else { return nil }
        var remaining = words[...]
        for index in start..<lines.count {
            for word in lines[index].split(whereSeparator: \.isWhitespace) {
                guard word == remaining.first else { return nil }
                remaining = remaining.dropFirst()
            }
            if remaining.isEmpty { return index + 1 }
        }
        return nil
    }

    private static func isOriginalBoundary(_ line: String) -> Bool {
        guard line.hasPrefix("--"), line.hasSuffix("--") else { return false }
        let label = line.trimmingCharacters(in: CharacterSet(charactersIn: "- ").union(.whitespaces)).lowercased()
        return ["original message", "ursprüngliche nachricht", "original-nachricht"].contains(label)
    }

    private static func isForwardBoundary(_ line: String) -> Bool {
        guard line.hasPrefix("--") || line.hasSuffix(":") else { return false }
        let label = line.trimmingCharacters(in: CharacterSet(charactersIn: "-: ").union(.whitespaces)).lowercased()
        return ["forwarded message", "begin forwarded message", "weitergeleitete nachricht",
                "anfang der weitergeleiteten nachricht", "beginn der weitergeleiteten nachricht"].contains(label)
    }

    /// Outlook/Exchange replies often have no quote prefixes. Require a recognizable header block.
    private static func outlookBodyStart(at index: Int, lines: [String]) -> Int? {
        func field(_ line: String) -> String? {
            guard let colon = line.prefix(12).firstIndex(of: ":"), colon < line.index(before: line.endIndex) else { return nil }
            return line[..<colon].lowercased()
        }
        let hasDivider = isOriginalBoundary(lines[index])
        var start = hasDivider ? index + 1 : index
        if hasDivider {
            while start < lines.count, lines[start].isEmpty { start += 1 }
        }
        let bodyAfterDivider = hasDivider ? start : nil
        guard start < lines.count, let sender = field(lines[start]), sender == "from" || sender == "von" else {
            return bodyAfterDivider
        }
        var hasDate = false
        var hasSubject = false
        var afterHeader = start + 1
        headers: for cursor in (start + 1)..<min(start + 12, lines.count) where !lines[cursor].isEmpty {
            switch field(lines[cursor]) {
            case "sent", "date", "gesendet", "datum": hasDate = true
            case "subject", "betreff": hasSubject = true
            case "to", "an", "cc", "bcc", "reply-to", "antwort an": break
            default: break headers
            }
            afterHeader = cursor + 1
        }
        return hasDate && hasSubject ? afterHeader : bodyAfterDivider
    }
}
