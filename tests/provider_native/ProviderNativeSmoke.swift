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

  static func checkUsageLedger() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("muse-usage-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let legacyJSON = """
      {"source":"group_chat","providerId":"p","providerName":"Fixture","model":"m",
       "requests":3,"inputTokens":10,"outputTokens":20,"totalTokens":30,"exactRequests":1}
      """
    let legacy = try JSONDecoder().decode(ByokModelDayUsage.self, from: Data(legacyJSON.utf8))
    try require(legacy.estimatedRequests == nil && legacy.unknownRequests == nil && legacy.exactTokens == nil, "historical provenance remains absent")
    let tracker = UsageTracker(userDataDir: dir)
    for (tokens, exact) in [(Int64(20), true), (Int64(11), false), (Int64(0), true)] {
      tracker.recordByok(source: "group_chat", providerId: "p", providerName: "Fixture", model: "m",
        inputTokens: tokens, outputTokens: 0, totalTokens: tokens, exact: exact)
    }
    let ledger = tracker.snapshot()
    let rows = ledger.days.compactMap { $0.byokModels["group_chat::p::m"] } +
      (ledger.hours ?? []).compactMap { $0.byokModels["group_chat::p::m"] }
    try require(rows.count == 2, "both day/hour")
    for row in rows {
      try require(row.requests == 3 && row.exactRequests == 1 && row.estimatedRequests == 1 && row.unknownRequests == 1, "daily/hourly request provenance")
      try require(row.totalTokens == 31 && row.exactTokens == 20 && row.estimatedTokens == 11, "classified token totals")
    }
    let roundTrip = try JSONDecoder().decode(UsageLedger.self, from: JSONEncoder().encode(ledger))
    try require(roundTrip == ledger, "usage ledger Codable round trip")
    print("PASS Swift legacy decode and ledger provenance")
  }

  static func main() async throws {
    try checkUsageLedger()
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
