import Foundation

/// Durable reservations count against the current calendar month before network I/O starts.
/// If a request may have reached the server and usage is unavailable, its reservation stands.
struct SpendingBook: Codable {
  var totals: [String: Double] = [:]
  var receipts: [CloudReceipt] = []
}
struct ModelPrice {
  let input, output: Double
  init(model: String) throws {
    switch model {
    case "gpt-6.2-sol": (input, output) = (2, 10)
    case "gpt-6.2-astra": (input, output) = (8, 40)
    default: throw IntelligenceError.unsupportedModel
    }
  }
  func cost(inputTokens: Int, outputTokens: Int) -> Double {
    (Double(inputTokens) * input + Double(outputTokens) * output) / 1_000_000
  }
}
private final class BlockRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}
struct OpenAIAnalysis: CloudAnalysis {
  private struct Response: Decodable {
    struct Usage: Decodable { let input_tokens, output_tokens: Int }
    struct Item: Decodable {
      struct Part: Decodable {
        let type: String
        let text: String?
      }
      let type: String
      let content: [Part]?
    }
    let output: [Item]
    let usage: Usage
    let status: String
  }
  func respond(to payload: SanitizedAnalysisRequest, key: String) async throws -> CloudReply {
    var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
    request.httpMethod = "POST"
    request.httpBody = payload.body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 90
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    let session = URLSession(
      configuration: configuration, delegate: BlockRedirects(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let (data, response) = try await session.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw IntelligenceError.service }
    let decoded = try JSONDecoder().decode(Response.self, from: data)
    guard decoded.status == "completed", decoded.usage.input_tokens >= 0,
      decoded.usage.output_tokens >= 0,
      let content = decoded.output.first(where: { $0.type == "message" })?.content,
      let text = content.first(where: { $0.type == "output_text" })?.text
    else { throw IntelligenceError.invalid }
    return .init(
      output: text, inputTokens: decoded.usage.input_tokens,
      outputTokens: decoded.usage.output_tokens)
  }
}
