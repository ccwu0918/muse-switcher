import Foundation

// Compile the real app transport and models, excluding only the production entrypoint.
private final class UsageCapture: @unchecked Sendable {
  private let lock = NSLock()
  private var value: ExternalApiUsage?
  func set(_ usage: ExternalApiUsage) { lock.lock(); defer { lock.unlock() }; value = usage }
  func get() -> ExternalApiUsage? { lock.lock(); defer { lock.unlock() }; return value }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
  guard condition() else { throw NSError(domain: "ProviderNativeSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

@main
struct ProviderNativeSmoke {
  static func turn(_ base: String, _ model: String) async throws -> (String, ExternalApiUsage?) {
    let captured = UsageCapture()
    let agent = ExternalAgentRecord(id: "fixture", kind: "openai_api", name: "fixture", baseUrl: base,
      apiKey: "", model: model, command: "", args: [], workdir: nil, createdAtMs: 0)
    let reply = try await executeOpenAiApiTurn(agent: agent, systemPrompt: "fixture system",
      userPrompt: "fixture user", onProgress: { _ in }, onUsage: { captured.set($0) })
    return (reply, captured.get())
  }

  static func main() async throws {
    let args = CommandLine.arguments
    try require(args.count == 2, "expected fixture base")
    let base = args[1]
    try require(base.hasPrefix("http://127.0.0.1:") && base.hasSuffix("/v1"), "fixture must be loopback")
    let (sse, est) = try await turn(base, "fixture-sse")
    try require(sse == "繁體中文" && est?.totalTokens == 7 && est?.exact == false, "SSE UTF-8/estimated usage")
    print("PASS Swift SSE and estimated usage")
    let (json, exact) = try await turn(base, "fixture-json")
    try require(json == "fixture JSON" && exact?.totalTokens == 5 && exact?.exact == true, "JSON exact usage")
    print("PASS Swift JSON and exact usage")
    var statusRejected = false
    do { _ = try await turn(base, "fixture-400") }
    catch { statusRejected = error.localizedDescription.contains("400") }
    try require(statusRejected, "HTTP 400 must fail")
    print("PASS Swift HTTP 400 rejection")
    var truncationRejected = false
    do { _ = try await turn(base, "fixture-truncated") }
    catch { truncationRejected = error.localizedDescription.contains("完成标记") }
    try require(truncationRejected, "truncated SSE must fail")
    print("PASS Swift truncated stream rejection")
  }
}
