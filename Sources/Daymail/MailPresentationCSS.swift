import Foundation

func htmlAttribute(_ name: String, _ value: String) -> String {
    let escaped = value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    return " " + name + "=\"" + escaped + "\""
}

struct MailImageReferences {
    let documentID: String
    private(set) var sources: [String: String] = [:]
    private var keys: [String: String] = [:]

    init(documentID: String) { self.documentID = documentID.lowercased() }

    static func link(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 16_384, !value.contains("\\"), value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let absolute = value.hasPrefix("//") ? "https:" + value : value
        guard let components = URLComponents(string: absolute), let url = components.url else { return nil }
        switch components.scheme?.lowercased() {
        case "http", "https":
            guard let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else { return nil }
        case "mailto":
            guard components.host == nil, !components.path.isEmpty || components.query != nil else { return nil }
        default: return nil
        }
        return url.absoluteString
    }

    mutating func register(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: String
        if value.prefix(4).lowercased() == "cid:" {
            guard value.count > 4, value.utf8.count <= 2048, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            source = "cid:" + value.dropFirst(4)
        } else if value.prefix(5).lowercased() == "data:" {
            guard let comma = value.firstIndex(of: ",") else { return nil }
            let header = value[..<comma].lowercased()
            let rasterTypes = ["png", "jpeg", "gif", "webp", "avif", "heic"]
            guard rasterTypes.contains(where: { header == "data:image/" + $0 + ";base64" }) else { return nil }
            let payload = value[value.index(after: comma)...].filter { !$0.isWhitespace }
            guard !payload.isEmpty, Data(base64Encoded: payload) != nil else { return nil }
            source = header + "," + payload
        } else {
            guard let url = Self.link(value), !url.lowercased().hasPrefix("mailto:") else { return nil }
            source = url
        }
        let key: String
        if let existing = keys[source] { key = existing }
        else {
            guard keys.count < 1024 else { return nil }
            key = String(keys.count)
            keys[source] = key
            sources[key] = source
        }
        return "daymail-image://" + documentID + "/" + key
    }

    mutating func srcset(_ input: String) -> String? {
        // URL tokens may contain commas (notably data URLs). Descriptors end at the next comma.
        var rest = input[...]
        var candidates: [String] = []
        while !rest.isEmpty, candidates.count < 32 {
            rest = rest.drop(while: { $0.isWhitespace || $0 == "," })
            let token = rest.prefix(while: { !$0.isWhitespace })
            guard !token.isEmpty else { break }
            rest = rest.dropFirst(token.count)
            let url = token.reversed().drop(while: { $0 == "," }).reversed()
            var descriptor = ""
            if !token.hasSuffix(",") {
                let suffix = rest.prefix(while: { $0 != "," })
                descriptor = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
                rest = rest.dropFirst(suffix.count)
            }
            if !descriptor.isEmpty {
                guard let unit = descriptor.last, unit == "w" || unit == "x",
                      descriptor.utf8.count <= 16, let number = Double(descriptor.dropLast()),
                      number.isFinite, number > 0 else { continue }
            }
            if let rewritten = register(String(url)) {
                candidates.append(rewritten + (descriptor.isEmpty ? "" : " " + descriptor))
            }
        }
        return candidates.isEmpty ? nil : candidates.joined(separator: ", ")
    }
}

/// Keep ordinary mail CSS, rewriting every supported image reference through the document's resource table.
/// Only emitted properties, functions and rule types reach WebKit. CSS bytes never become HTML markup.
enum MailPresentationCSS {
    struct Declaration {
        let key: String
        let value: String
        let important: Bool
    }

    private static let properties: Set<String> = [
        "color", "background", "background-color", "background-image", "background-position", "background-repeat",
        "background-size", "background-origin", "background-clip", "font", "font-family", "font-size", "font-style",
        "font-weight", "font-variant", "line-height", "letter-spacing", "word-spacing", "text-transform", "text-align",
        "text-decoration", "text-decoration-color", "text-decoration-line", "text-indent", "vertical-align", "direction",
        "white-space", "word-break", "overflow-wrap", "display", "visibility", "width", "max-width", "height",
        "min-height", "max-height", "box-sizing", "border", "border-width", "border-style", "border-color",
        "border-radius", "border-top", "border-right", "border-bottom", "border-left",
        "border-collapse", "border-spacing", "table-layout", "padding", "padding-top", "padding-right", "padding-bottom",
        "padding-left", "margin", "margin-top", "margin-right", "margin-bottom", "margin-left", "list-style-type",
        "float", "clear", "overflow", "overflow-x", "overflow-y", "object-fit", "object-position"
    ]
    private static let functions: Set<String> = [
        "rgb", "rgba", "hsl", "hsla", "calc", "min", "max", "clamp", "linear-gradient", "radial-gradient"
    ]
    private static let mediaCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.,/:%() \t\r\n")
    private static let selectorCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_#.*:\">+~=[]' \t\r\n")
    private static let valueCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_#.,/%+\"'\t\r\n"))
    private static let identifierCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

    static func validMedia(_ input: String) -> Bool {
        !input.isEmpty && input.utf8.count <= 512 && input.rangeOfCharacter(from: mediaCharacters.inverted) == nil
    }

    static func declarations(_ input: String) -> [Declaration] {
        var result: [Declaration] = []
        for field in split(input[...], on: ";") {
            guard let colon = field.firstIndex(of: ":") else { continue }
            let key = field[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var value = field[field.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let important = value.suffix(10).lowercased() == "!important"
            if important { value = value.dropLast(10).trimmingCharacters(in: .whitespacesAndNewlines) }
            result.append(Declaration(key: key, value: value, important: important))
        }
        return result
    }

    static func value(_ input: String, for key: String, images: inout MailImageReferences) -> String? {
        guard properties.contains(key), !input.isEmpty else { return nil }
        var result = ""
        var start = input.startIndex
        var position = start
        var depth = 0
        while position != input.endIndex {
            let character = input[position]
            if character == "(" {
                let identifier = input[..<position].reversed().prefix(while: {
                    $0.unicodeScalars.allSatisfy(identifierCharacters.contains)
                })
                let function = String(identifier.reversed()).lowercased()
                if function == "url" {
                    guard key == "background" || key == "background-image" else { return nil }
                    guard let (source, end) = imageArgument(input[input.index(after: position)...]),
                          let url = images.register(source) else { return nil }
                    result += input[start..<position] + "(" + url + ")"
                    position = input.index(after: end)
                    start = position
                    continue
                }
                guard functions.contains(function), depth < 8 else { return nil }
                depth += 1
            } else if character == ")" {
                guard depth > 0 else { return nil }
                depth -= 1
            } else if !character.unicodeScalars.allSatisfy(valueCharacters.contains) { return nil }
            position = input.index(after: position)
        }
        guard depth == 0 else { return nil }
        result += input[start...]
        return result
    }

    private static func imageArgument(_ input: Substring) -> (String, String.Index)? {
        let argument = input.drop(while: \.isWhitespace)
        if let quote = argument.first, quote == "\"" || quote == "'" {
            let rest = argument.dropFirst()
            guard let endQuote = rest.firstIndex(of: quote) else { return nil }
            let remainder = rest[rest.index(after: endQuote)...].drop(while: \.isWhitespace)
            guard remainder.first == ")" else { return nil }
            return (String(rest[..<endQuote]), remainder.startIndex)
        }
        guard let end = argument.firstIndex(of: ")") else { return nil }
        return (argument[..<end].trimmingCharacters(in: .whitespacesAndNewlines), end)
    }

    static func rules(_ input: String, images: inout MailImageReferences) -> String {
        guard input.utf8.count <= 256 * 1024 else { return "" }
        var clean = ""
        var rest = input[...]
        while let open = rest.range(of: "/*") {
            clean += rest[..<open.lowerBound] + " "
            guard let close = rest[open.upperBound...].range(of: "*/") else { rest = ""; break }
            rest = rest[close.upperBound...]
        }
        clean += rest
        return rules(clean[...], depth: 0, images: &images)
    }

    private static func rules(_ input: Substring, depth: Int, images: inout MailImageReferences) -> String {
        guard depth <= 3 else { return "" }
        var result = ""
        var start = input.startIndex
        var bodyStart: String.Index?
        var braces = 0
        var quote: Character?
        for i in input.indices {
            let char = input[i]
            if let activeQuote = quote {
                if char == activeQuote { quote = nil }
            } else if char == "\"" || char == "'" { quote = char }
            else if char == "{", braces == 0 { bodyStart = i; braces = 1 }
            else if char == "{" { braces += 1 }
            else if char == ";", braces == 0 { start = input.index(after: i) }
            else if char == "}", braces > 0 {
                braces -= 1
                guard braces == 0, let opening = bodyStart else { continue }
                let header = input[start..<opening].trimmingCharacters(in: .whitespacesAndNewlines)
                let body = input[input.index(after: opening)..<i]
                start = input.index(after: i)
                if Task.isCancelled { return "" }
                if header.prefix(6).lowercased() == "@media" {
                    let condition = header.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
                    if validMedia(condition) {
                        let nested = rules(body, depth: depth + 1, images: &images)
                        if !nested.isEmpty { result += "@media " + condition + "{" + nested + "}" }
                    }
                } else if !header.hasPrefix("@"), header.utf8.count <= 2048 {
                    let selectors = header.split(separator: ",").compactMap(scopedSelector)
                    guard !selectors.isEmpty else { continue }
                    let body = declarations(String(body)).compactMap { declaration -> String? in
                        guard let css = value(declaration.value, for: declaration.key, images: &images) else { return nil }
                        return declaration.key + ":" + css + (declaration.important ? " !important" : "")
                    }
                    if !body.isEmpty { result += selectors.joined(separator: ",") + "{" + body.joined(separator: ";") + "}" }
                }
            }
        }
        return result
    }

    private static func scopedSelector(_ input: Substring) -> String? {
        let selector = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selector.isEmpty, selector.rangeOfCharacter(from: selectorCharacters.inverted) == nil else { return nil }
        let scoped = selector.replacingOccurrences(of: #"(?i)(?<![A-Z0-9._#-])(body|html)(?![A-Z0-9_-])|:root\b"#,
                                                   with: ".daymail-body", options: .regularExpression)
        return "#daymail-message " + scoped
    }

    private static func split(_ input: Substring, on delimiter: Character) -> [Substring] {
        var fields: [Substring] = []
        var start = input.startIndex
        var depth = 0
        var quote: Character?
        for i in input.indices {
            let char = input[i]
            if let activeQuote = quote {
                if char == activeQuote { quote = nil }
            } else if char == "\"" || char == "'" { quote = char }
            else if char == "(" { depth += 1 }
            else if char == ")", depth > 0 { depth -= 1 }
            else if char == delimiter, depth == 0 {
                fields.append(input[start..<i])
                start = input.index(after: i)
            }
        }
        fields.append(input[start...])
        return fields
    }
}
