import Foundation

/// The fully supported route: the person's own OpenAI API key against
/// `api.openai.com`, billed to their Platform account at API rates.
public struct OpenAIKeyAssistant: APIKeyAssistant {
    /// Where the key is kept in the Keychain.
    public static let keychainAccount = "api-key"
    /// A model every API account has, used until the person picks another.
    public static let defaultModel = "gpt-5-mini"

    public let displayName = "OpenAI"
    public let provider = AssistProvider.openAI
    public var model: String
    public var systemPrompt: String?
    private let apiKey: String
    private let transport: HTTPTransport

    public init(apiKey: String, model: String, systemPrompt: String? = nil, transport: HTTPTransport = URLSessionTransport()) {
        self.apiKey = apiKey
        self.model = model
        self.systemPrompt = systemPrompt
        self.transport = transport
    }

    public func respond(to request: AssistRequest) async throws -> AssistResponse {
        try await streamedAnswer(
            to: request,
            systemPrompt: systemPrompt,
            url: provider.baseURL.appending(path: "responses"),
            headers: authorizationHeaders,
            transport: transport,
            decoder: ResponsesStreamDecoder(requestedModel: model),
            body: body(instructions:input:)
        )
    }

    /// Checks the key by listing models: the result the Test button shows, and
    /// the list the Model picker offers.
    public func availableModels() async throws -> [AssistModel] {
        let entries = try await listedEntries(at: provider.baseURL.appending(path: "models"), headers: authorizationHeaders, transport: transport)
        return Self.textModels(entries.compactMap { $0["id"] as? String }).map { AssistModel(slug: $0, displayName: $0) }
    }

    func body(instructions: String, input: String) -> [String: Any] {
        [
            "model": model,
            "instructions": instructions,
            "input": [[
                "type": "message",
                "role": "user",
                "content": [["type": "input_text", "text": input]],
            ]],
            "store": false,
            "stream": true,
        ]
    }

    private var authorizationHeaders: [String: String] {
        ["Authorization": "Bearer \(apiKey)"]
    }

    /// The chat-capable `gpt-*` models, leaving out audio, image, realtime,
    /// search and transcription variants, which the Responses call cannot use.
    static func textModels(_ ids: [String]) -> [String] {
        let excluded = ["audio", "image", "realtime", "search", "transcribe", "tts", "embedding", "moderation", "instruct"]
        return ids
            .filter { $0.hasPrefix("gpt-") && !excluded.contains(where: $0.contains) }
            .sorted()
    }
}
