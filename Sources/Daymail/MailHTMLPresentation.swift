import Foundation
import libxml2

/// Rebuild the message from text and a small set of typed presentation values.
enum MailHTMLPresentation {
    static func fragment(_ source: String) throws -> String {
        let size = source.utf8.count
        guard size <= 2 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        guard !source.localizedCaseInsensitiveContains("<!ENTITY") else { throw CocoaError(.fileReadCorruptFile) }
        // MIME has already decoded this String. A second charset guess can corrupt accents and punctuation.
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        guard let document = source.withCString({ htmlReadMemory($0, Int32(size), nil, "UTF-8", Int32(options)) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { xmlFreeDoc(document) }
        guard let root = xmlDocGetRootElement(document) else { throw CocoaError(.fileReadCorruptFile) }
        var writer = FragmentWriter()
        try writer.append(root, depth: 0)
        guard writer.textCount > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return writer.parts.joined()
    }

    static let stylesheet = """
        :root { color-scheme: light dark; color: CanvasText; background: Canvas; font: 15px -apple-system, system-ui, sans-serif; }
        *, *::before, *::after { box-sizing: border-box; }
        #daymail-message { max-width: 46rem; margin-inline: auto; line-height: 1.55; overflow-wrap: anywhere; }
        p, ul, ol, dl, blockquote, pre { margin: 0 0 .85em; }
        h1, h2, h3, h4, h5, h6 { line-height: 1.22; text-wrap: pretty; margin: .95em 0 .35em; }
        h1 { font-size: 1.85rem; } h2 { font-size: 1.5rem; } h3 { font-size: 1.2rem; }
        h4, h5, h6 { font-size: 1rem; }
        :is(h1,h2,h3,h4,h5,h6,p,blockquote,pre,ul,ol):first-child { margin-block-start: 0; }
        :is(h1,h2,h3,h4,h5,h6,p,blockquote,pre,ul,ol):last-child { margin-block-end: 0; }
        li + li { margin-top: .2em; } ul, ol, dd { padding-inline-start: 1.45em; }
        blockquote { border-inline-start: 3px solid GrayText; padding-inline-start: .9em; }
        pre, code { font: .9em ui-monospace, Menlo, monospace; }
        pre { white-space: pre-wrap; line-height: 1.5; padding: .6em .8em; background: color-mix(in srgb, CanvasText 6%, Canvas); }
        hr { border: 0; border-top: 1px solid color-mix(in srgb, CanvasText 22%, Canvas); margin: 1em 0; }
        br + br + br { display: none; }
        table { max-width: 100%; border-collapse: collapse; }
        .data-table-container { max-width: 100%; overflow-x: auto; }
        th, td { vertical-align: top; overflow-wrap: anywhere; }
        th { text-align: start; font-weight: 600; }
        table.data > :is(thead,tbody,tfoot) > tr > :is(th,td) { padding: .3em .55em; }
        table.data > :is(thead,tbody,tfoot) > tr > th { border-bottom: 1px solid color-mix(in srgb, CanvasText 22%, Canvas); }
        table.layout { width: 100%; } .image-description { font-size: .92em; }
        @media (max-width: 520px) {
          table.layout, table.layout > :is(thead,tbody,tfoot), table.layout > tr,
          table.layout > :is(thead,tbody,tfoot) > tr, table.layout > tr > :is(td,th),
          table.layout > :is(thead,tbody,tfoot) > tr > :is(td,th) { display: block; width: auto; }
        }
        """
}

private struct FragmentWriter {
    static let replacements = ["a": "span", "font": "span", "center": "div", "body": "div"]
    static let allowed: Set<String> = [
        "p", "br", "div", "span", "h1", "h2", "h3", "h4", "h5", "h6", "strong", "b", "em", "i", "u", "s", "del",
        "blockquote", "ul", "ol", "li", "dl", "dt", "dd", "table", "caption", "thead", "tbody", "tfoot", "tr", "td",
        "th", "pre", "code", "hr", "small", "sup", "sub", "section", "article", "header", "footer", "address"
    ]
    static let ignored: Set<String> = [
        "head", "title", "script", "style", "form", "object", "iframe", "frame", "embed", "svg", "math", "link", "meta",
        "base", "template", "noscript", "button", "input", "select", "textarea", "audio", "video", "canvas"
    ]
    static let filler = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{AD}\u{34F}\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}"))

    private struct Table {
        let cellPadding: Int?
        var hasNestedTable = false
        var hasHeader = false
    }

    var parts: [String] = []
    var textCount = 0
    private var ruleCount = 0
    private var nodes = 0
    private var tables: [Table] = []

    init() {}

    mutating func append(_ pointer: xmlNodePtr, depth: Int, preformatted: Bool = false) throws {
        nodes += 1
        guard depth < 96, nodes <= 80_000 else { throw CocoaError(.fileReadTooLarge) }
        let node = pointer.pointee
        if node.type == XML_TEXT_NODE || node.type == XML_CDATA_SECTION_NODE {
            if let bytes = node.content { appendText(String(cString: bytes), preformatted: preformatted) }
            return
        }
        guard node.type == XML_ELEMENT_NODE, let nameBytes = node.name else { return }
        let name = String(cString: nameBytes).lowercased()
        guard !Self.ignored.contains(name) else { return }
        let element = Element(pointer: pointer)
        let style = element.declarations
        guard !element.isHidden(style: style) else { return }

        if name == "img" {
            if let alt = element.imageDescription {
                parts.append("<span class=\"image-description\">")
                appendText(alt)
                parts.append("</span>")
            }
            return
        }
        // Strip an anchor's destination while retaining its inline text formatting.
        let tag = Self.replacements[name] ?? name
        let allowed = Self.allowed.contains(tag)
        let start = parts.count
        let priorText = textCount
        let priorRules = ruleCount
        if tag == "hr" { ruleCount += 1 }
        if allowed { parts.append("") }
        var dataTable = false
        if tag == "table" {
            if !tables.isEmpty { tables[tables.count - 1].hasNestedTable = true }
            tables.append(Table(cellPadding: element["cellpadding"].flatMap { boundedPixels($0) }))
        } else if ["caption", "thead", "th"].contains(tag), !tables.isEmpty {
            tables[tables.count - 1].hasHeader = true
        }
        var child = node.children
        while let current = child {
            try append(current, depth: depth + 1, preformatted: preformatted || tag == "pre")
            child = current.pointee.next
        }
        guard allowed else { return }
        var attributes = element.attributes(for: tag, style: style, cellPadding: tables.last?.cellPadding, centered: name == "center")
        if tag == "table" {
            let table = tables.removeLast()
            let role = element["role"]?.lowercased()
            let layout = role == "presentation" || role == "none" || (role == nil && table.hasNestedTable && !table.hasHeader)
            dataTable = !layout
            attributes += layout ? " class=\"layout\" role=\"presentation\"" : " class=\"data\""
        }
        // Marketing templates use empty paragraphs, panels and whole rows as fixed-height spacers.
        if ["p", "div", "section", "tr", "table"].contains(tag), textCount == priorText, ruleCount == priorRules {
            parts.removeLast(parts.count - start)
        } else if tag == "br" || tag == "hr" {
            parts[start] = "<" + tag + "/>"
        } else {
            parts[start] = (dataTable ? "<div class=\"data-table-container\">" : "") + "<" + tag + attributes + ">"
            parts.append("</" + tag + ">")
            if dataTable { parts.append("</div>") }
        }
    }

    private mutating func appendText(_ text: String, preformatted: Bool = false) {
        if text.rangeOfCharacter(from: Self.filler.inverted) != nil {
            textCount += 1
        } else if !preformatted {
            parts.append(" ")
            return
        }
        parts.append(text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;"))
    }
}

private struct Element {
    let pointer: xmlNodePtr

    subscript(_ name: String) -> String? {
        guard let attribute = xmlHasProp(pointer, name) else { return nil }
        guard let value = attribute.pointee.children else { return "" }
        guard value.pointee.type == XML_TEXT_NODE, value.pointee.next == nil,
              let bytes = value.pointee.content else { return nil }
        return String(cString: bytes)
    }

    var declarations: [(key: String, value: String)] {
        guard let style = self["style"] else { return [] }
        return style.split(separator: ";").compactMap { declaration in
            guard let colon = declaration.firstIndex(of: ":") else { return nil }
            let key = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var value = declaration[declaration.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value.hasSuffix("!important") { value = String(value.dropLast(10)).trimmingCharacters(in: .whitespacesAndNewlines) }
            return (key, value)
        }
    }

    func isHidden(style: [(key: String, value: String)]) -> Bool {
        if self["hidden"] != nil { return true }
        if style.contains(where: {
            ($0.key == "display" && $0.value == "none") || ($0.key == "visibility" && $0.value == "hidden")
                || ($0.key == "mso-hide" && $0.value == "all")
        }) { return true }
        let clipped = style.contains { $0.key == "overflow" && $0.value == "hidden" }
        return clipped && style.contains { ["height", "max-height"].contains($0.key) && boundedPixels($0.value) == 0 }
    }

    var imageDescription: String? {
        guard let alt = self["alt"]?.trimmingCharacters(in: .whitespacesAndNewlines), !alt.isEmpty,
              self["role"]?.lowercased() != "presentation", self["aria-hidden"]?.lowercased() != "true" else { return nil }
        for axis in ["width", "height"] {
            if let source = self[axis], let size = boundedPixels(source), size <= 2 { return nil }
        }
        return String(alt.prefix(512))
    }

    func attributes(for tag: String, style: [(key: String, value: String)], cellPadding: Int?, centered: Bool) -> String {
        var attributes = ""
        var css: [String] = []
        if tag == "td" || tag == "th" {
            for name in ["colspan", "rowspan"] {
                if let source = self[name], let count = Int(source), (2...100).contains(count) {
                    attributes += " \(name)=\"\(count)\""
                }
            }
            if let scope = self["scope"]?.lowercased(), ["row", "col", "rowgroup", "colgroup"].contains(scope) {
                attributes += " scope=\"\(scope)\""
            }
            if let cellPadding { css.append("padding:\(cellPadding)px") }
        }
        if tag == "ol", let source = self["start"], let start = Int(source), (-100_000...100_000).contains(start) {
            attributes += " start=\"\(start)\""
        }
        if let dir = self["dir"]?.lowercased(), ["rtl", "ltr", "auto"].contains(dir) {
            attributes += " dir=\"\(dir)\""
        }
        if let align = self["align"]?.lowercased(), ["left", "center", "right", "justify"].contains(align) {
            css.append("text-align:" + align)
        } else if centered { css.append("text-align:center") }
        if let valign = self["valign"]?.lowercased(), ["top", "middle", "bottom", "baseline"].contains(valign) {
            css.append("vertical-align:" + valign)
        }
        let fontSize = style.last(where: { $0.key == "font-size" }).flatMap { boundedPixels($0.value, minimum: 12, maximum: 34) }
        for declaration in style {
            if let safe = cssValue(declaration.value, for: declaration.key, fontSize: fontSize ?? 15) {
                css.append(declaration.key + ":" + safe)
            }
        }
        if !css.isEmpty { attributes += " style=\"" + css.joined(separator: ";") + "\"" }
        return attributes
    }
}

// Only canonical numbers and known keywords cross this boundary. Sender CSS, selectors, URLs and colors do not.
private func cssValue(_ value: String, for key: String, fontSize: Int) -> String? {
    switch key {
    case "padding", "margin", "padding-left", "padding-right", "padding-top", "padding-bottom",
         "margin-left", "margin-right", "margin-top", "margin-bottom":
        let values = value.split(whereSeparator: \.isWhitespace)
        let maxValues = key == "padding" || key == "margin" ? 4 : 1
        guard (1...maxValues).contains(values.count) else { return nil }
        let lengths = values.compactMap { boundedPixels(String($0)) }
        guard lengths.count == values.count else { return nil }
        return lengths.map { "\($0)px" }.joined(separator: " ")
    case "font-size": return boundedPixels(value, minimum: 12, maximum: 34).map { "\($0)px" }
    case "line-height":
        let ratio: Double?
        if value.hasSuffix("%") {
            ratio = Double(value.dropLast()).map { $0 / 100 }
        } else if let relative = Double(value) {
            ratio = relative
        } else {
            ratio = boundedPixels(value, maximum: 68).map { Double($0) / Double(fontSize) }
        }
        guard let ratio, ratio.isFinite, ratio > 0 else { return nil }
        return String(min(2, max(1.15, ratio)))
    case "font-weight": return ["normal","bold","400","500","600","700","800","900"].contains(value) ? value : nil
    case "font-style": return ["normal","italic","oblique"].contains(value) ? value : nil
    case "text-align": return ["left","right","center","justify","start","end"].contains(value) ? value : nil
    case "vertical-align": return ["top","middle","bottom","baseline"].contains(value) ? value : nil
    case "text-decoration": return ["underline","line-through"].contains(value) ? value : nil
    default: return nil
    }
}

private func boundedPixels(_ value: String, minimum: Int = 0, maximum: Int = 28) -> Int? {
    let source = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let units: [(String, Double)] = [("rem", 15), ("em", 15), ("px", 1), ("pt", 4.0 / 3)]
    let unit = units.first { source.hasSuffix($0.0) }
    let digits = unit.map { String(source.dropLast($0.0.count)) } ?? source
    guard let number = Double(digits), number.isFinite, number >= 0 else { return nil }
    return Int(min(Double(maximum), max(Double(minimum), (number * (unit?.1 ?? 1)).rounded())))
}
