import Foundation
import libxml2

enum MailVisualStyle: String, Sendable {
    case original, reader
}

struct MailHTMLDocument: Sendable {
    let fragment: String
    let stylesheet: String
    let images: [String: String]
    let didHideQuotedHistory: Bool
}

/// Both styles are rebuilt from parsed mail. Only the native loader receives the original image locations.
enum MailHTMLPresentation {
    static func prepare(_ source: String, style: MailVisualStyle, documentID: String,
                        hidesQuotedHistory: Bool = false) throws -> MailHTMLDocument {
        try Task.checkCancellation()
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
        var writer = FragmentWriter(style: style, documentID: documentID, hidesQuotedHistory: hidesQuotedHistory)
        try writer.append(root, depth: 0)
        // A message consisting entirely of a citation or forward still needs a readable body.
        if writer.didHideQuotedHistory && writer.contentCount == 0 {
            writer = FragmentWriter(style: style, documentID: documentID, hidesQuotedHistory: false)
            try writer.append(root, depth: 0)
        }
        try Task.checkCancellation()
        guard writer.contentCount > 0 || !writer.images.sources.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let css = style == .reader ? readerStylesheet : originalStylesheet + "\n" + writer.styles.joined(separator: "\n")
        return MailHTMLDocument(fragment: writer.parts.joined(), stylesheet: css, images: writer.images.sources,
                                didHideQuotedHistory: writer.didHideQuotedHistory)
    }

    private static let originalStylesheet = """
        :root { color-scheme: light; color: #141414; background: white; font: 16px -apple-system, system-ui, sans-serif; }
        #daymail-message { overflow-wrap: anywhere; max-width: 100%; }
        .daymail-body { max-width: 100%; overflow-x: auto; }
        table, img { max-width: 100% !important; }
        img { height: auto; vertical-align: middle; }
        """

    private static let readerStylesheet = """
        :root { color-scheme: light dark; color: CanvasText; background: Canvas; font: 17px -apple-system, system-ui, sans-serif; }
        *, *::before, *::after { box-sizing: border-box; }
        #daymail-message { line-height: 1.55; overflow-wrap: anywhere; }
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
        table.layout { width: 100%; } img { max-width: 100%; height: auto; }
        @media (max-width: 520px) {
          table.layout, table.layout > :is(thead,tbody,tfoot), table.layout > tr,
          table.layout > :is(thead,tbody,tfoot) > tr, table.layout > tr > :is(td,th),
          table.layout > :is(thead,tbody,tfoot) > tr > :is(td,th) { display: block; width: auto; }
        }
        """
}

private struct FragmentWriter {
    static let replacements = ["font": "span", "center": "div", "body": "div"]
    static let allowed: Set<String> = [
        "p", "br", "div", "span", "h1", "h2", "h3", "h4", "h5", "h6", "strong", "b", "em", "i", "u", "s", "del",
        "blockquote", "ul", "ol", "li", "dl", "dt", "dd", "table", "caption", "thead", "tbody", "tfoot", "tr", "td",
        "a", "picture", "colgroup", "col", "th", "pre", "code", "hr", "small", "sup", "sub", "section", "article", "header", "footer", "address"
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
    let visualStyle: MailVisualStyle
    var styles: [String] = []
    var images: MailImageReferences
    var contentCount = 0
    let hidesQuotedHistory: Bool
    private(set) var didHideQuotedHistory = false
    private var ruleCount = 0
    private var nodes = 0
    private var tables: [Table] = []

    init(style: MailVisualStyle, documentID: String, hidesQuotedHistory: Bool) {
        visualStyle = style
        self.hidesQuotedHistory = hidesQuotedHistory
        images = MailImageReferences(documentID: documentID)
    }

    mutating func append(_ pointer: xmlNodePtr, depth: Int, preformatted: Bool = false) throws {
        nodes += 1
        if nodes.isMultiple(of: 128) { try Task.checkCancellation() }
        guard depth < 96, nodes <= 80_000 else { throw CocoaError(.fileReadTooLarge) }
        let node = pointer.pointee
        if node.type == XML_TEXT_NODE || node.type == XML_CDATA_SECTION_NODE {
            if let bytes = node.content { appendText(String(cString: bytes), preformatted: preformatted) }
            return
        }
        guard node.type == XML_ELEMENT_NODE, let nameBytes = node.name else { return }
        let name = String(cString: nameBytes).lowercased()
        let element = Element(pointer: pointer)
        if name == "style", visualStyle == .original {
            let media = element["media"]
            if let media, !MailPresentationCSS.validMedia(media) { return }
            let css = MailPresentationCSS.rules(element.textChildren, images: &images)
            if !css.isEmpty { styles.append(media.map { "@media " + $0 + "{" + css + "}" } ?? css) }
            return
        }
        if name == "head" {
            if visualStyle == .original {
                var child = node.children
                while let current = child {
                    if current.pointee.type == XML_ELEMENT_NODE, let name = current.pointee.name,
                       String(cString: name).lowercased() == "style" {
                        try append(current, depth: depth + 1)
                    }
                    child = current.pointee.next
                }
            }
            return
        }
        guard !Self.ignored.contains(name) else { return }
        let declarations = MailPresentationCSS.declarations(element["style"] ?? "")
        // Original retains responsive display overrides, including mobile-only blocks.
        if visualStyle == .reader && element.isHidden(style: declarations) { return }
        if element["hidden"] != nil { return }

        if name == "img" || name == "source" {
            appendImage(element, name: name, declarations: declarations)
            // libxml's HTML parser can nest picture's fallback img inside an unclosed HTML5 source.
            if name == "img" { return }
        }
        let tag = Self.replacements[name] ?? name
        let allowed = Self.allowed.contains(tag)
        let start = parts.count
        let priorText = contentCount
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
        let omitted = hidesQuotedHistory && !preformatted && tag != "pre" && tag != "code"
            ? HTMLReplyHistory.omittedChildren(of: pointer) : []
        if !omitted.isEmpty { didHideQuotedHistory = true }
        var child = node.children
        while let current = child {
            if !omitted.contains(current) {
                try append(current, depth: depth + 1, preformatted: preformatted || tag == "pre")
            }
            child = current.pointee.next
        }
        guard allowed else { return }
        var attributes = element.attributes(name: name, tag: tag, style: declarations, visualStyle: visualStyle,
                                            cellPadding: tables.last?.cellPadding, images: &images)
        if let source = element["href"], tag == "a", let destination = MailImageReferences.link(source) {
            attributes += htmlAttribute("href", destination)
        }
        if attributes.contains("daymail-image://") { contentCount += 1 }
        if tag == "table" {
            let table = tables.removeLast()
            let role = element["role"]?.lowercased()
            let layout = role == "presentation" || role == "none" || (role == nil && table.hasNestedTable && !table.hasHeader)
            if visualStyle == .reader {
                dataTable = !layout
                attributes += layout ? " class=\"layout\" role=\"presentation\"" : " class=\"data\""
            } else if layout { attributes += " role=\"presentation\"" }
        }
        // Marketing templates use empty paragraphs, panels and whole rows as fixed-height spacers.
        if visualStyle == .reader, ["p", "div", "section", "tr", "table"].contains(tag),
           contentCount == priorText, ruleCount == priorRules {
            parts.removeLast(parts.count - start)
        } else if tag == "br" || tag == "hr" || tag == "col" {
            parts[start] = "<" + tag + attributes + "/>"
        } else {
            parts[start] = (dataTable ? "<div class=\"data-table-container\">" : "") + "<" + tag + attributes + ">"
            parts.append("</" + tag + ">")
            if dataTable { parts.append("</div>") }
        }
    }

    private mutating func appendImage(_ element: Element, name: String, declarations: [MailPresentationCSS.Declaration]) {
        if let width = element["width"].flatMap({ boundedPixels($0) }),
           let height = element["height"].flatMap({ boundedPixels($0) }), width <= 2, height <= 2 { return }
        var attributes = ""
        if name == "img", let source = element["src"], let url = images.register(source) {
            attributes += htmlAttribute("src", url)
        }
        if let candidates = element["srcset"], let srcset = images.srcset(candidates) {
            attributes += htmlAttribute("srcset", srcset)
            if let sizes = element["sizes"], MailPresentationCSS.validMedia(sizes) { attributes += htmlAttribute("sizes", sizes) }
        }
        if name == "source" {
            guard !attributes.isEmpty else { return }
            if let media = element["media"] {
                guard MailPresentationCSS.validMedia(media) else { return }
                attributes += htmlAttribute("media", media)
            }
        } else {
            let alt = element.imageDescription ?? ""
            if attributes.isEmpty {
                if !alt.isEmpty { appendText(alt) }
                return
            }
            attributes += htmlAttribute("alt", alt)
            attributes += element.attributes(name: name, tag: name, style: declarations, visualStyle: visualStyle,
                                             cellPadding: nil, images: &images)
            contentCount += 1
        }
        parts.append("<" + name + attributes + "/>")
    }

    private mutating func appendText(_ text: String, preformatted: Bool = false) {
        if text.rangeOfCharacter(from: Self.filler.inverted) != nil {
            contentCount += 1
        } else if !preformatted {
            parts.append(" ")
            return
        }
        parts.append(text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;"))
    }
}

/// Identify reply boundaries in the parsed MIME alternative, before the writer registers links or images.
private enum HTMLReplyHistory {
    static func omittedChildren(of parent: xmlNodePtr) -> Set<xmlNodePtr> {
        var omitted = Set<xmlNodePtr>()
        var previous: xmlNodePtr?
        var child = parent.pointee.children
        while let node = child {
            child = node.pointee.next
            guard !isSpacer(node) else { continue }
            defer { previous = node }
            guard let tag = tagName(node) else { continue }
            let element = Element(pointer: node)

            let classes = (element["class"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
            if tag == "div", element["id"]?.lowercased() == "divrplyfwdmsg" || classes.contains("outlookmessageheader"),
               isOutlookHeader(text(of: node)), let body = nextContent(after: node),
               let bodyTag = tagName(body), ["div", "p", "table", "blockquote"].contains(bodyTag) {
                // Outlook emits the header and the quoted body as siblings. Leave a separately
                // authored postscript following the quoted container in place.
                omitted.insert(node)
                omitted.insert(body)
                continue
            }

            guard tag == "blockquote" || tag == "div" else { continue }
            let marked = (tag == "blockquote" && (element["type"]?.lowercased() == "cite"
                || (Element(pointer: parent)["class"] ?? "").split(whereSeparator: \.isWhitespace).contains("gmail_quote")))
                || classes.contains("gmail_quote") || classes.contains("yahoo_quoted")
            guard marked || tag == "blockquote" else { continue }
            let adjacentHeader = previous.map { text(of: $0) } ?? ""
            let attribution = isAttribution(adjacentHeader)
                || previous.map { (Element(pointer: $0)["class"] ?? "").split(whereSeparator: \.isWhitespace).contains("gmail_attr") } == true
            guard marked || attribution else { continue }
            // Gmail often wraps its header, quotations AND interleaved answers in a div.
            // Process its quote blocks separately so authored siblings survive.
            if tag == "div", classes.contains("gmail_quote"), hasBlockquote(in: node) { continue }
            guard !isForwardHeader(adjacentHeader), !isForwardHeader(text(of: node)) else { continue }
            omitted.insert(node)
            if attribution, let previous { omitted.insert(previous) }
        }
        return omitted
    }

    private static func tagName(_ node: xmlNodePtr) -> String? {
        guard node.pointee.type == XML_ELEMENT_NODE, let name = node.pointee.name else { return nil }
        return String(cString: name)
    }

    private static func isSpacer(_ node: xmlNodePtr) -> Bool {
        node.pointee.type == XML_COMMENT_NODE || xmlIsBlankNode(node) == 1 || tagName(node) == "br"
    }

    private static func nextContent(after node: xmlNodePtr) -> xmlNodePtr? {
        var next = node.pointee.next
        while let current = next, isSpacer(current) { next = current.pointee.next }
        return next
    }

    private static func hasBlockquote(in node: xmlNodePtr) -> Bool {
        var child = node.pointee.children
        while let current = child {
            if tagName(current) == "blockquote" || hasBlockquote(in: current) { return true }
            child = current.pointee.next
        }
        return false
    }

    private static func text(of node: xmlNodePtr) -> String {
        // Inspect only a bounded prefix. A candidate can be a whole thread with nested links and markup.
        var prefix: [UInt8] = []
        var remainingNodes = 128
        func append(_ candidate: xmlNodePtr) {
            remainingNodes -= 1
            let value = candidate.pointee
            if (value.type == XML_TEXT_NODE || value.type == XML_CDATA_SECTION_NODE), let content = value.content {
                let length = strnlen(UnsafeRawPointer(content).assumingMemoryBound(to: CChar.self), 1024 - prefix.count)
                prefix.append(contentsOf: UnsafeBufferPointer(start: content, count: length))
            } else if tagName(candidate) == "br" {
                prefix.append(32)
            } else {
                var child = value.children
                while let current = child, remainingNodes > 0, prefix.count < 1024 {
                    append(current)
                    child = current.pointee.next
                }
            }
        }
        append(node)
        return String(decoding: prefix, as: UTF8.self).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isAttribution(_ text: String) -> Bool {
        guard text.count < 400, text.hasSuffix(":") else { return false }
        return (text.hasPrefix("on ") && text.hasSuffix(" wrote:"))
            || (text.hasPrefix("am ") && text.contains(" schrieb"))
            || (text.hasPrefix("le ") && text.hasSuffix(" a écrit :"))
    }

    private static func isForwardHeader(_ text: String) -> Bool {
        let start = text.drop(while: { $0 == "-" || $0 == " " })
        return ["forwarded message", "begin forwarded message", "weitergeleitete nachricht",
                "anfang der weitergeleiteten nachricht"].contains { start.hasPrefix($0) }
    }

    private static func isOutlookHeader(_ text: String) -> Bool {
        (text.hasPrefix("from:") && text.contains("subject:") && (text.contains("sent:") || text.contains("date:")))
            || (text.hasPrefix("von:") && text.contains("betreff:") && (text.contains("gesendet:") || text.contains("datum:")))
    }
}

private struct Element {
    let pointer: xmlNodePtr

    var textChildren: String {
        var result = ""
        var child = pointer.pointee.children
        while let current = child {
            let node = current.pointee
            if node.type == XML_TEXT_NODE || node.type == XML_CDATA_SECTION_NODE, let bytes = node.content {
                result += String(cString: bytes)
            }
            child = node.next
        }
        return result
    }

    subscript(_ name: String) -> String? {
        guard let attribute = xmlHasProp(pointer, name) else { return nil }
        guard let value = attribute.pointee.children else { return "" }
        guard value.pointee.type == XML_TEXT_NODE, value.pointee.next == nil,
              let bytes = value.pointee.content else { return nil }
        return String(cString: bytes)
    }

    func isHidden(style: [MailPresentationCSS.Declaration]) -> Bool {
        if style.contains(where: {
            ($0.key == "display" && $0.value.lowercased() == "none") || ($0.key == "visibility" && $0.value.lowercased() == "hidden")
                || ($0.key == "mso-hide" && $0.value.lowercased() == "all")
        }) { return true }
        let clipped = style.contains { $0.key == "overflow" && $0.value.lowercased() == "hidden" }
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

    func attributes(name: String, tag: String, style: [MailPresentationCSS.Declaration], visualStyle: MailVisualStyle,
                    cellPadding: Int?, images: inout MailImageReferences) -> String {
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
            if visualStyle == .reader, let cellPadding { css.append("padding:\(cellPadding)px") }
        }
        if tag == "ol", let source = self["start"], let start = Int(source), (-100_000...100_000).contains(start) {
            attributes += " start=\"\(start)\""
        }
        if let dir = self["dir"]?.lowercased(), ["rtl", "ltr", "auto"].contains(dir) {
            attributes += " dir=\"\(dir)\""
        }
        if let align = self["align"]?.lowercased(), ["left", "center", "right", "justify"].contains(align) {
            if visualStyle == .original {
                attributes += htmlAttribute("align", align)
            } else { css.append("text-align:" + align) }
        } else if name == "center" { css.append("text-align:center") }
        if let valign = self["valign"]?.lowercased(), ["top", "middle", "bottom", "baseline"].contains(valign) {
            css.append("vertical-align:" + valign)
        }
        if tag == "img" || visualStyle == .original {
            for axis in ["width", "height"] {
                if let length = self[axis]?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if let number = Int(length), (1...8192).contains(number) {
                        attributes += htmlAttribute(axis, String(number))
                    } else if length.hasSuffix("%"), let percent = Int(length.dropLast()), (1...100).contains(percent) {
                        css.append(axis + ":" + String(percent) + "%")
                    }
                }
            }
        }
        if let source = self["background"], let url = images.register(source) {
            css.append("background-image:url(" + url + ")")
        }
        if visualStyle == .original {
            let classes = (self["class"] ?? "").split(whereSeparator: \.isWhitespace).prefix(64)
            let names = ((name == "body" ? ["daymail-body"] : []) + classes.map(String.init)).joined(separator: " ")
            if !names.isEmpty { attributes += htmlAttribute("class", names) }
            if let id = self["id"], !id.lowercased().hasPrefix("daymail-") { attributes += htmlAttribute("id", String(id.prefix(256))) }
            if tag == "table" {
                for key in ["cellpadding", "cellspacing", "border"] {
                    if let n = self[key].flatMap(Int.init), (0...128).contains(n) { attributes += htmlAttribute(key, String(n)) }
                }
            }
            if name == "font", let size = self["size"].flatMap(Int.init), (1...7).contains(size) {
                css.append("font-size:" + ["x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large"][size - 1])
            }
            for (key, attr) in [("background-color", "bgcolor"), ("color", "color"), ("font-family", "face"),
                                ("color", "text")] {
                if let value = self[attr], let safe = MailPresentationCSS.value(value, for: key, images: &images) {
                    css.append(key + ":" + safe)
                }
            }
        }
        let fontSize = style.last(where: { $0.key == "font-size" }).flatMap { boundedPixels($0.value, minimum: 12, maximum: 34) }
        for declaration in style {
            let safe: String?
            if visualStyle == .original || (["background", "background-image"].contains(declaration.key)
                && declaration.value.localizedCaseInsensitiveContains("url(")) {
                safe = MailPresentationCSS.value(declaration.value, for: declaration.key, images: &images)
            } else {
                safe = cssValue(declaration.value.lowercased(), for: declaration.key, fontSize: fontSize ?? 15)
            }
            if let safe {
                css.append(declaration.key + ":" + safe + (declaration.important && visualStyle == .original ? " !important" : ""))
            }
        }
        if !css.isEmpty { attributes += htmlAttribute("style", css.joined(separator: ";")) }
        return attributes
    }
}

// Reader typography and spacing use canonical numbers and a small set of keywords.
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
