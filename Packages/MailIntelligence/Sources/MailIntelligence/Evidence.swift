import Foundation
import ImageIO
import PDFKit
import Vision

struct PreparedEvidence: Codable, Sendable {
  var reference: Int
  var sender, subject, body: String
  var signals: [String]
  var linkHosts: [String]?
  var receivedAt: String?
  var incomplete: Bool
  var replyAuthor: ReplyAuthor?
  var isReplyTarget: Bool?
  var savedNoteKind: SavedReplyNote.Kind?
  var sourceAuthor: ReplyAuthor?
  static let knownSignals = Set([
    "dmarc:pass", "dmarc:fail", "spf:pass", "spf:fail", "dkim:pass", "dkim:fail",
    "reply-to:mismatch", "link:mismatch", "footer:placeholders",
  ])
  static func prepare(_ message: MessageEvidence, reference: Int, limit: Int, isReplyTarget: Bool? = nil) -> Self {
    let body = isReplyTarget == nil ? message.body : AuthoredMailText.removingQuotedTail(in: message.body)
    var text = String(body.prefix(limit))
    var partial =
      message.incomplete || body.count > limit || message.attachments.count > 4
      || message.subject.count > 500
    let deadline = Date().addingTimeInterval(8)
    for attachment in message.attachments.prefix(4) {
      let remaining = limit - text.count - 1
      guard remaining > 0, Date() < deadline, attachment.data.count <= 12 * 1024 * 1024 else {
        partial = true
        break
      }
      let (excerpt, truncated) = extract(attachment, limit: remaining, deadline: deadline)
      text += "\n" + excerpt
      partial = partial || truncated
    }
    return .init(
      reference: reference, sender: String(message.sender.prefix(320)),
      subject: String(message.subject.prefix(500)), body: text,
      signals: message.securitySignals.filter { knownSignals.contains($0.lowercased()) }.map {
        $0.lowercased()
      },
      linkHosts: message.linkHosts.isEmpty
        ? nil : Array(message.linkHosts.prefix(24)).map { String($0.prefix(255)) },
      receivedAt: message.receivedAt?.ISO8601Format(),
      incomplete: partial || message.linkHosts.count > 24,
      replyAuthor: isReplyTarget == nil ? nil : message.replyAuthor, isReplyTarget: isReplyTarget)
  }
  private static func extract(_ item: EvidenceAttachment, limit: Int, deadline: Date) -> (
    String, Bool
  ) {
    let type = item.mimeType.lowercased().components(separatedBy: ";")[0]
    if type == "application/pdf", let pdf = PDFDocument(data: item.data), !pdf.isLocked {
      var text = ""
      var partial = pdf.pageCount > 10 || pdf.pageCount == 0
      for number in 0..<min(10, pdf.pageCount) {
        guard Date() < deadline, text.count < limit, let page = pdf.page(at: number) else {
          partial = true
          break
        }
        var pageText = page.string ?? ""
        if pageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          let image = page.thumbnail(of: CGSize(width: 1200, height: 1600), for: .mediaBox)
          if let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            pageText = recognize(pixels)
          }
        }
        partial = partial || pageText.isEmpty || pageText.count + text.count + 1 > limit
        text += String(("\n" + pageText).prefix(limit - text.count))
      }
      return (text, partial)
    }
    if type.hasPrefix("image/"), let source = CGImageSourceCreateWithData(item.data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceThumbnailMaxPixelSize: 2000,
          kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
    {
      let text = recognize(image)
      return (
        String(text.prefix(limit)),
        text.isEmpty || text.count > limit || CGImageSourceGetCount(source) > 1
      )
    }
    return ("", true)
  }
  private static func recognize(_ image: CGImage) -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLanguages = ["en-US", "de-DE"]
    request.recognitionLevel = .accurate
    do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return "" }
    return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
      ?? ""
  }
}
