import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import MailIntelligence

final class AttachmentTests: XCTestCase {
  private func drawText(into context: CGContext) {
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 900, height: 140))
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
        "Helvetica" as CFString, 48, nil),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
    ]
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: "Invoice due tomorrow", attributes: attributes))
    context.textPosition = CGPoint(x: 25, y: 50)
    CTLineDraw(line, context)
  }
  func testExtractPDFAndImageTextLocally() throws {
    let pdf = NSMutableData()
    let consumer = try XCTUnwrap(CGDataConsumer(data: pdf as CFMutableData))
    var bounds = CGRect(x: 0, y: 0, width: 900, height: 140)
    let pdfContext = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
    pdfContext.beginPDFPage(nil)
    drawText(into: pdfContext)
    pdfContext.endPDFPage()
    pdfContext.closePDF()
    let bitmap = try XCTUnwrap(
      CGContext(
        data: nil, width: 900, height: 140, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    drawText(into: bitmap)
    let image = try XCTUnwrap(bitmap.makeImage())
    let png = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    for (type, bytes) in [("application/pdf", pdf), ("image/png", png)] {
      let evidence = MessageEvidence(
        id: "1", sender: "", subject: "", body: "",
        attachments: [.init(mimeType: type, data: bytes as Data)])
      let extracted = PreparedEvidence.prepare(evidence, reference: 1, limit: 500)
      XCTAssertTrue(extracted.body.localizedCaseInsensitiveContains("invoice due tomorrow"), type)
      XCTAssertFalse(extracted.incomplete, type)
    }
  }
}
