import Foundation

/// IMAP4rev1 uses modified UTF-7 before a client has ENABLEd UTF8=ACCEPT.
enum MailboxName {
    static func encode(_ name: String) throws -> String {
        guard !name.isEmpty, !name.containsControl else { throw MailTransportError.invalidMailbox }
        var output = ""
        var bytes = Data()
        func flush() {
            if !bytes.isEmpty {
                output += "&" + bytes.base64EncodedString().replacingOccurrences(of: "/", with: ",").replacingOccurrences(of: "=", with: "") + "-"
                bytes.removeAll(keepingCapacity: true)
            }
        }
        for unit in name.utf16 {
            if (0x20...0x7e).contains(unit) {
                flush()
                output += unit == 38 ? "&-" : String(UnicodeScalar(unit)!)
            } else {
                bytes.append(UInt8(unit >> 8))
                bytes.append(UInt8(truncatingIfNeeded: unit))
            }
        }
        flush()
        return output
    }

    static func decode(_ name: String) -> String {
        var output = ""
        var rest = name[...]
        while let amp = rest.firstIndex(of: "&") {
            output += rest[..<amp]
            let start = rest.index(after: amp)
            guard let end = rest[start...].firstIndex(of: "-") else { return output + rest[amp...] }
            var part = String(rest[start..<end]).replacingOccurrences(of: ",", with: "/")
            part += String(repeating: "=", count: (4 - part.count % 4) % 4)
            if part.isEmpty { output += "&" }
            else if let bytes = Data(base64Encoded: part), let decoded = String(data: bytes, encoding: .utf16BigEndian) { output += decoded }
            else { output += rest[amp...end] }
            rest = rest[rest.index(after: end)...]
        }
        return output + rest
    }
}
