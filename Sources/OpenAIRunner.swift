import Foundation

/// A summary or interview request to a model API that the person can cancel.
protocol SummaryAPIRunner: AnyObject { func cancel() }
extension ClaudeRunner: SummaryAPIRunner {}

/// Why an OpenAI request failed, from its HTTP status and error body (spike 5).
enum OpenAIFailure: Error, Equatable {
    case invalidKey
    case missingPermission(String)
    case modelUnavailable
    case contextTooLong
    /// A request bigger than the account's tokens-per-minute limit: waiting won't help.
    case tooLongForLimits(requested: Int?, limit: Int?)
    case rateLimited
    case billing(String)
    case refusal
    case incomplete(String)
    case server(Int)
    case badOutput
    case other(Int, String?)

    var message: String {
        switch self {
        case .invalidKey:
            return "OpenAI didn’t accept the saved API key. It may be wrong, expired, or revoked. Create a new key in your OpenAI dashboard and replace it in Settings."
        case .missingPermission(let scope):
            return "This OpenAI key works but isn’t allowed to do this (\(scope)). Give the key permission in your OpenAI project, or use an unrestricted key."
        case .modelUnavailable:
            return "This OpenAI key can’t use \(OpenAIRunner.modelID). Check the project’s model access in your OpenAI dashboard."
        case .contextTooLong:
            return "This source is too long for \(OpenAIRunner.modelID). Shorten it, or summarize it in parts."
        case .tooLongForLimits(let requested, let limit):
            let sizes = requested.flatMap { requested in limit.map { " It needs about \(requested.formatted()) tokens at once; your limit is \($0.formatted()) a minute." } } ?? ""
            return "This source is too long for your OpenAI account’s current limits.\(sizes) Shorten it, or raise your usage tier in your OpenAI dashboard. Trying again won’t help."
        case .rateLimited:
            return "OpenAI is rate limiting requests. Wait a little and try again."
        case .billing(let code):
            switch code {
            case "credit_balance_exhausted": return "Your OpenAI organization has no prepaid credits left. Add credits in your OpenAI billing settings."
            case "organization_spend_limit_exceeded": return "Your OpenAI organization reached its spending limit. Raise it in your OpenAI billing settings."
            case "project_spend_limit_exceeded": return "This OpenAI project reached its spending limit. Raise the project’s limit in your OpenAI dashboard."
            case "api_key_spend_limit_exceeded": return "This OpenAI key reached its own spending limit. Raise the key’s limit or use another key."
            case "organization_usage_limit_exceeded": return "Your OpenAI organization reached its monthly usage limit. It resets next month, or you can ask OpenAI for a higher tier."
            default: return "Your OpenAI account is out of quota. Check billing in your OpenAI dashboard."
            }
        case .refusal:
            return "The OpenAI model declined to summarize this source."
        case .incomplete(let reason):
            return reason == "max_output_tokens"
                ? "OpenAI stopped before the summary was complete. Try again."
                : "OpenAI stopped before the summary was complete (\(reason)). Try again."
        case .server(let status):
            return "OpenAI is unavailable right now (HTTP \(status)). Wait a little and try again, or choose another summarizer."
        case .badOutput:
            return "OpenAI didn’t return a complete, readable summary. Try again."
        case .other(let status, let code):
            return "OpenAI couldn’t complete the request (HTTP \(status)\(code.map { ", " + $0 } ?? "")). Try again."
        }
    }

    /// Temporary failures, worth trying again later. Billing, limits and keys never are.
    var isTemporary: Bool {
        switch self { case .rateLimited, .server, .incomplete: return true; default: return false }
    }

    func appError(_ suffix: String) -> AppError {
        isTemporary ? .unavailable(message + " " + suffix) : .message(message + " " + suffix)
    }
}

enum OpenAIClassifier {
    static let billingCodes: Set<String> = ["credit_balance_exhausted", "organization_spend_limit_exceeded",
        "project_spend_limit_exceeded", "api_key_spend_limit_exceeded", "organization_usage_limit_exceeded",
        "insufficient_quota", "billing_hard_limit_reached", "billing_not_active"]

    private struct Body: Decodable {
        struct Detail: Decodable { let message: String?; let type: String?; let code: String? }
        let error: Detail?
    }

    static func classify(status: Int, body: Data) -> OpenAIFailure {
        let detail = (try? JSONDecoder().decode(Body.self, from: body))?.error
        let code = detail?.code ?? "", type = detail?.type ?? ""
        let message = (detail?.message ?? "").lowercased()
        // Billing first: it shares 429 with rate limits and must never look temporary.
        if billingCodes.contains(code) { return .billing(code) }
        if type == "insufficient_quota" { return .billing(code.isEmpty ? "insufficient_quota" : code) }
        if code == "context_length_exceeded" || message.contains("context length") || message.contains("context window") || message.contains("maximum context") {
            return .contextTooLong
        }
        if code == "model_not_found" { return .modelUnavailable }
        switch status {
        case 401, 403:
            if let range = message.range(of: "missing scopes:") {
                var scope = String(message[range.upperBound...].trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace && $0 != "," })
                while scope.hasSuffix(".") { scope.removeLast() }
                return .missingPermission(scope.isEmpty ? "missing scope" : scope)
            }
            if message.contains("insufficient permissions") { return .missingPermission("insufficient permissions") }
            return status == 401 ? .invalidKey : .other(status, code.isEmpty ? nil : code)
        case 404: return .modelUnavailable
        case 429:
            // On a low usage tier, a large source fails with a tokens-per-minute 429 that no wait
            // can fix: "Request too large for … on tokens per min (TPM): Limit 30000, Requested 512000."
            if type == "tokens" || message.contains("tokens per min") {
                let (limit, requested) = (number(after: "limit ", in: message), number(after: "requested ", in: message))
                if message.contains("request too large") || (limit != nil && requested != nil && requested! > limit!) {
                    return .tooLongForLimits(requested: requested, limit: limit)
                }
            }
            return .rateLimited
        case 500...599: return .server(status)
        default: return .other(status, code.isEmpty ? (type.isEmpty ? nil : type) : code)
        }
    }

    private static func number(after label: String, in message: String) -> Int? {
        guard let range = message.range(of: label) else { return nil }
        let digits = message[range.upperBound...].prefix { $0.isNumber || $0 == "," }.filter(\.isNumber)
        return Int(digits)
    }
}

/// Reads a Responses API reply. The JSON has no output_text field (that's an SDK helper), so
/// the text comes from the message items' output_text parts; a refusal part wins over any text.
enum OpenAIResponse {
    private struct Envelope: Decodable {
        struct Part: Decodable { let type: String; let text: String? }
        struct Item: Decodable { let type: String; let content: [Part]? }
        struct Incomplete: Decodable { let reason: String? }
        struct Usage: Decodable { let input_tokens: Int; let output_tokens: Int }
        let status: String?
        let incomplete_details: Incomplete?
        let output: [Item]?
        let usage: Usage?
        private enum CodingKeys: String, CodingKey { case status, incomplete_details, output, usage }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            status = try fields.decodeIfPresent(String.self, forKey: .status)
            incomplete_details = try? fields.decodeIfPresent(Incomplete.self, forKey: .incomplete_details)
            output = try fields.decodeIfPresent([Item].self, forKey: .output)
            // Usage is optional: it must never stop a good summary from showing.
            usage = try? fields.decodeIfPresent(Usage.self, forKey: .usage)
        }
    }

    static func text(_ data: Data, onUsage: (TokenUsage) -> Void = { _ in }) -> Result<String, OpenAIFailure> {
        guard data.count <= 2_000_000, let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return .failure(.badOutput) }
        let parts = (envelope.output ?? []).filter { $0.type == "message" }.flatMap { $0.content ?? [] }
        if parts.contains(where: { $0.type == "refusal" }) { return .failure(.refusal) }
        if envelope.status == "incomplete" { return .failure(.incomplete(envelope.incomplete_details?.reason ?? "unknown")) }
        guard envelope.status == nil || envelope.status == "completed" else { return .failure(.other(200, envelope.status)) }
        let text = parts.filter { $0.type == "output_text" }.compactMap(\.text).joined()
        guard !text.isEmpty else { return .failure(.badOutput) }
        if let usage = envelope.usage, let tokens = TokenUsage(input: usage.input_tokens, output: usage.output_tokens) { onUsage(tokens) }
        return .success(text)
    }
}

/// Summaries and interviews through OpenAI's Responses API with the person's own key: strict
/// Structured Outputs from the same schemas Codex and Claude use, and `store` off.
final class OpenAIRunner: SummaryAPIRunner, @unchecked Sendable {
    static let modelID = "gpt-6-luna"
    static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    private let lock = NSLock()
    private let session: URLSession
    private let timeout: TimeInterval
    private var task: URLSessionDataTask?
    private var cancelled = false

    init(session: URLSession? = nil, timeout: TimeInterval = 600) {
        if let session { self.session = session } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            self.session = URLSession(configuration: configuration)
        }
        self.timeout = timeout
    }

    func cancel() {
        lock.lock(); cancelled = true; let active = task; lock.unlock()
        active?.cancel()
    }

    static func body(_ modelRequest: ModelRequest, schemaName: String) throws -> [String: Any] {
        let schema = try JSONSerialization.jsonObject(with: Data(contentsOf: modelRequest.schema))
        return [
            "model": modelID,
            "instructions": modelRequest.instructions,
            "input": modelRequest.payload,
            "store": false,
            "max_output_tokens": 32_000,
            "text": ["format": ["type": "json_schema", "name": schemaName, "schema": schema, "strict": true]]
        ]
    }

    func execute(_ modelRequest: ModelRequest, apiKey: String, onUsage: (TokenUsage) -> Void = { _ in }) throws -> Data {
        let unchanged = "Your clipboard is unchanged."
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError.message("Add your OpenAI API key in Settings before summarizing. \(unchanged)")
        }
        let name = modelRequest.schema.lastPathComponent.hasPrefix("Interview") ? "note_ferry_interview" : "note_ferry_summary"
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: Self.body(modelRequest, schemaName: name))

        let completed = DispatchSemaphore(value: 0)
        var data: Data?, response: URLResponse?, networkError: Error?
        let active = session.dataTask(with: request) { data = $0; response = $1; networkError = $2; completed.signal() }
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        task = active
        lock.unlock()
        defer { lock.lock(); task = nil; lock.unlock() }
        active.resume()
        guard completed.wait(timeout: .now() + timeout) == .success else {
            active.cancel()
            lock.lock(); let wasCancelled = cancelled; lock.unlock()
            if wasCancelled { throw CancellationError() }
            throw AppError.unavailable("OpenAI took longer than 10 minutes. \(unchanged) Try again.")
        }
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        if wasCancelled { throw CancellationError() }
        if networkError != nil {
            throw AppError.unavailable("OpenAI couldn’t connect. Check your internet connection and try again. \(unchanged)")
        }
        guard let http = response as? HTTPURLResponse, let data else {
            throw AppError.message("OpenAI returned no response. \(unchanged) Try again.")
        }
        guard http.statusCode == 200 else { throw OpenAIClassifier.classify(status: http.statusCode, body: data).appError(unchanged) }
        switch OpenAIResponse.text(data, onUsage: onUsage) {
        case .success(let text): return Data(text.utf8)
        case .failure(let failure): throw failure.appError(unchanged)
        }
    }

    func run(transcript: String, context: String = "", clarifications: [Clarification] = [], resources: URL, apiKey: String, onUsage: (TokenUsage) -> Void = { _ in }) throws -> Summary {
        let request = try ModelRequest.summary(transcript: transcript, context: context, clarifications: clarifications, resources: resources)
        return try ModelRequest.decodeSummary(execute(request, apiKey: apiKey, onUsage: onUsage))
    }

    func interview(transcript: String, context: String, history: [Clarification], resources: URL, apiKey: String, onUsage: (TokenUsage) -> Void = { _ in }) throws -> InterviewBatch {
        let request = try ModelRequest.interview(transcript: transcript, context: context, history: history, resources: resources)
        return try ModelRequest.decodeInterview(execute(request, apiKey: apiKey, onUsage: onUsage), source: transcript, history: history)
    }
}

/// Connect in Settings: lists models to check the key, then asks the model for one word, which
/// tells a working key from one that can't use the model. No note content is sent.
final class OpenAIKeyVerifier {
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session { self.session = session } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = 20
            configuration.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: configuration)
        }
    }

    func verify(_ key: String, completion: @escaping (Result<Void, Error>) -> Void) {
        let unreachable = AppError.message("Could not reach OpenAI. Check your connection and try again; the key remains saved.")
        var models = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
        models.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        session.dataTask(with: models) { data, response, error in
            guard error == nil, let http = response as? HTTPURLResponse else { completion(.failure(unreachable)); return }
            if http.statusCode != 200 {
                let failure = OpenAIClassifier.classify(status: http.statusCode, body: data ?? Data())
                // A key without permission to list models can still summarize; the ping decides.
                if case .missingPermission = failure {} else { completion(.failure(AppError.message(failure.message))); return }
            }
            var ping = URLRequest(url: OpenAIRunner.endpoint)
            ping.httpMethod = "POST"
            ping.setValue("application/json", forHTTPHeaderField: "Content-Type")
            ping.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            // No reasoning and room to answer: max_output_tokens counts reasoning tokens too, and a
            // reply cut off before the word isn't proof the key can summarize.
            ping.httpBody = try? JSONSerialization.data(withJSONObject: [
                "model": OpenAIRunner.modelID, "input": "Reply with the single word OK.", "store": false,
                "max_output_tokens": 64, "reasoning": ["effort": "none"]] as [String: Any])
            self.session.dataTask(with: ping) { data, response, error in
                guard error == nil, let http = response as? HTTPURLResponse else { completion(.failure(unreachable)); return }
                if http.statusCode == 200 {
                    switch OpenAIResponse.text(data ?? Data()) {
                    case .success: completion(.success(()))
                    case .failure(let failure): completion(.failure(AppError.message("OpenAI accepted the key but didn’t finish a test reply. " + failure.message)))
                    }
                    return
                }
                completion(.failure(AppError.message(OpenAIClassifier.classify(status: http.statusCode, body: data ?? Data()).message)))
            }.resume()
        }.resume()
    }
}
