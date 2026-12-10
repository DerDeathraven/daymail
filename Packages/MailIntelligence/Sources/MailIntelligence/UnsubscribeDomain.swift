import Foundation

extension SenderRiskPolicy {
  // An owner-selected company rule must not cover an entire registry or private hosting suffix.
  private static let unsubscribeSuffixes: Set<String> = {
    guard let url = Bundle.module.url(forResource: "public_suffix_list", withExtension: "dat"),
          let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return Set(text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("//") }.map(String.init))
  }()

  public static func isPublicSuffix(_ host: String) -> Bool {
    // The PSL stores Unicode labels while the sender-address parser stores IDNA ASCII.
    let domain = (URLComponents(string: "https://" + host)?.host ?? host).lowercased()
    // If the database is unavailable, choose the exact-address rule.
    guard !unsubscribeSuffixes.isEmpty else { return true }
    if unsubscribeSuffixes.contains("!" + domain) { return false }
    if unsubscribeSuffixes.contains(domain) { return true }
    guard let dot = domain.firstIndex(of: ".") else { return true }
    return unsubscribeSuffixes.contains("*." + domain[domain.index(after: dot)...])
  }
}
