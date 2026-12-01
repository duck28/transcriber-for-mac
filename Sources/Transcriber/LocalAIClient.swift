import Foundation

enum LocalAIError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

/// Ollama is contacted only on this computer. Models and services are installed by the user.
struct LocalAIClient {
    let baseURL: URL
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: LocalRedirects(), delegateQueue: nil)
    }()

    init(address: String) throws {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              Self.isLocal(url), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else {
            throw LocalAIError.message("Enter a local Ollama address such as http://127.0.0.1:11434. Remote servers are not supported.")
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if components.host?.lowercased() == "localhost" { components.host = "127.0.0.1" }
        baseURL = components.url!
    }

    static func isLocal(_ url: URL) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "")
    }

    func models() async throws -> [String] {
        let response = try await request("api/tags")
        let models = response["models"] as? [[String: Any]] ?? []
        return models.compactMap { item in
            guard let name = item["name"] as? String, !Self.isCloud(name),
                  (item["remote_host"] as? String ?? "").isEmpty,
                  (item["remote_model"] as? String ?? "").isEmpty else { return nil }
            return name
        }.sorted()
    }

    /// Cloud models can be exposed by a local Ollama server too; reject those before sending transcript text.
    @discardableResult
    func requireLocalModel(_ name: String) async throws -> String {
        guard !name.isEmpty, !Self.isCloud(name) else {
            throw LocalAIError.message("Choose a locally installed model. Ollama cloud models are not supported.")
        }
        let info = try await request("api/show", body: ["model": name])
        guard (info["remote_host"] as? String ?? "").isEmpty,
              (info["remote_model"] as? String ?? "").isEmpty else {
            throw LocalAIError.message("This model runs remotely. Choose a downloaded local model instead.")
        }
        guard let modelInfo = info["model_info"] as? [String: Any], !modelInfo.isEmpty else {
            throw LocalAIError.message("No local model weights were found. Download this model in Ollama first.")
        }
        if let modified = info["modified_at"] as? String { return modified }
        let data = try JSONSerialization.data(withJSONObject: modelInfo, options: .sortedKeys)
        return String(data: data, encoding: .utf8) ?? name
    }

    func chat(model: String, instruction: String, content: String, format: [String: Any]? = nil) async throws -> String {
        try Task.checkCancellation()
        var body: [String: Any] = [
            "model": model, "stream": false, "think": false, "keep_alive": "5m",
            "messages": [["role": "system", "content": instruction], ["role": "user", "content": content]],
            "options": ["temperature": 0.2, "num_ctx": 16384, "num_predict": 2048]
        ]
        if let format { body["format"] = format }
        let response = try await request("api/chat", body: body)
        if response["done_reason"] as? String == "length" {
            throw LocalAIError.message("The model reached its output limit. Try a shorter transcript or a more focused request.")
        }
        let message = response["message"] as? [String: Any]
        guard let text = message?["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalAIError.message("The model returned no text. Try another local instruction model.")
        }
        return text
    }

    func embed(model: String, texts: [String]) async throws -> [[Double]] {
        try Task.checkCancellation()
        let response = try await request("api/embed", body: ["model": model, "input": texts, "truncate": false])
        guard let vectors = response["embeddings"] as? [[Double]], vectors.count == texts.count,
              vectors.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isFinite) }) else {
            throw LocalAIError.message("The embedding model returned invalid vectors. Choose a local embedding model in Settings.")
        }
        return vectors
    }

    private static func isCloud(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains(":cloud") || lower.contains("-cloud")
    }

    private func request(_ endpoint: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(endpoint))
        request.timeoutInterval = 600
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await Self.session.data(for: request) }
        catch let error as URLError where error.code == .cannotConnectToHost || error.code == .cannotFindHost {
            throw LocalAIError.message("Cannot connect to Ollama. Start Ollama on this Mac and check its address in Settings.")
        }
        try Task.checkCancellation()
        guard data.count < 16_000_000 else { throw LocalAIError.message("Ollama returned an unexpectedly large response.") }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LocalAIError.message(object["error"] as? String ?? "Ollama rejected the request. Check the installed model and server version.")
        }
        if let error = object["error"] as? String { throw LocalAIError.message(error) }
        return object
    }
}

private final class LocalRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(LocalAIClient.isLocal) == true ? request : nil)
    }
}
