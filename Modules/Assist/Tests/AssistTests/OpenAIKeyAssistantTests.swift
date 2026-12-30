@testable import Assist
import XCTest

/// OpenAI's Responses API through the assistant the app uses. The fixtures
/// cover its event and error shapes.
final class OpenAIKeyAssistantTests: XCTestCase {
    private let request = AssistRequest(instruction: "Reply yes", selectedText: "Can you make Friday?", applicationName: "Mail", locale: "en_US")

    private func assistant(model: String = "m", systemPrompt: String? = nil, transport: HTTPTransport) -> OpenAIKeyAssistant {
        OpenAIKeyAssistant(apiKey: "sk-1", model: model, systemPrompt: systemPrompt, transport: transport)
    }

    private func assistant(model: String = "m", status: Int = 200, headers: [String: String] = [:], body: String) -> OpenAIKeyAssistant {
        assistant(model: model, transport: FakeTransport { _ in .init(status: status, headers: headers, body: body) })
    }

    private func assertFails(
        _ expected: AssistError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("expected an error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? AssistError, expected, "\(error)", file: file, line: line)
        }
    }

    func testConcatenatesOutputTextDeltasAndReadsUsage() async throws {
        let response = try await assistant(model: "gpt-6-luna", body: Fixture.text("chatgpt-stream.sse")).respond(to: request)
        XCTAssertEqual(response.text, "Hi Sam,\n\nWe'll confirm pricing by Friday. Could you keep the sandbox open until validation ends?")
        XCTAssertEqual(response.model, "gpt-6-luna")
        XCTAssertEqual(response.usage, AssistUsage(inputTokens: 1204, outputTokens: 38))
    }

    func testSendsOneStreamedResponsesRequest() async throws {
        let sse = try Fixture.text("chatgpt-stream.sse")
        let transport = FakeTransport { _ in .init(status: 200, headers: ["Content-Type": "text/event-stream"], body: sse) }
        _ = try await assistant(model: "gpt-6-luna", systemPrompt: "Be brief in {application}.", transport: transport).respond(to: request)

        XCTAssertEqual(transport.requestCount, 1)
        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.timeoutInterval, 60)
        XCTAssertEqual(sent.allHTTPHeaderFields, [
            "Authorization": "Bearer sk-1",
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
        ])
        let body = try XCTUnwrap(sent.jsonBody)
        XCTAssertEqual(Set(body.keys), ["model", "instructions", "input", "store", "stream"])
        XCTAssertEqual(body["model"] as? String, "gpt-6-luna")
        XCTAssertEqual(body["instructions"] as? String, "Be brief in Mail.")
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        XCTAssertEqual(input.first?["type"] as? String, "message")
        XCTAssertEqual(input.first?["role"] as? String, "user")
        let content = try XCTUnwrap(input.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content.first?["type"] as? String, "input_text")
        XCTAssertEqual(content.first?["text"] as? String, AssistPrompt.input(for: request))
    }

    func testFallsBackToTheCompletedOutputWhenNoDeltasArrive() async throws {
        let response = try await assistant(model: "gpt-5-mini", body: Fixture.text("completed-without-deltas.sse")).respond(to: request)
        XCTAssertEqual(response.text, "Please send me the report by Monday.")
        XCTAssertEqual(response.model, "gpt-5-mini-2026-08-07")
        XCTAssertEqual(response.usage, AssistUsage(inputTokens: 212, outputTokens: 9))
    }

    func testStreamThatEndsEarlyKeepsWhatArrived() async throws {
        let sse = """
        data: {"type":"response.output_text.delta","delta":"Half"}
        data: {"type":"response.output_text.delta","delta":" an answer"}
        """
        let response = try await assistant(body: sse).respond(to: request)
        XCTAssertEqual(response.text, "Half an answer")
        XCTAssertEqual(response.model, "m")
        XCTAssertNil(response.usage)
    }

    func testFailedResponseEventThrowsItsError() async throws {
        let failed = try assistant(body: Fixture.text("response-failed.sse"))
        await assertFails(.server(provider: "OpenAI", status: 200, message: "The model produced invalid content.")) {
            _ = try await failed.respond(to: request)
        }
    }

    func testEmptyStreamIsANetworkError() async {
        await assertFails(.network("The response ended before any text arrived.")) {
            _ = try await assistant(body: "").respond(to: request)
        }
    }

    func testACompletedAnswerOfOnlyWhitespaceIsEmpty() async {
        let sse = """
        data: {"type":"response.output_text.delta","delta":" \\n"}
        data: {"type":"response.completed","response":{"model":"m"}}
        """
        await assertFails(.emptyResponse) { _ = try await assistant(body: sse).respond(to: request) }
    }

    func testStatusErrorsMap() async throws {
        await assertFails(.invalidAPIKey(provider: "OpenAI")) {
            _ = try await assistant(status: 401, body: "").respond(to: request)
        }
        await assertFails(.modelUnavailable("x")) {
            _ = try await assistant(model: "x", status: 404, body: #"{"error":{"message":"The model `x` does not exist","code":"model_not_found"}}"#).respond(to: request)
        }
        await assertFails(.server(provider: "OpenAI", status: 500, message: nil)) {
            _ = try await assistant(status: 500, body: "oops").respond(to: request)
        }
    }

    func testA429IsARateLimitWithTheServersMessage() async throws {
        let limited = try assistant(model: "gpt-5-mini", status: 429, headers: ["Retry-After": "1"], body: Fixture.text("api-429.json"))
        do {
            _ = try await limited.respond(to: request)
            XCTFail("expected an error")
        } catch AssistError.rateLimited("OpenAI", let retryAfter, let message) {
            XCTAssertEqual(retryAfter, 1)
            XCTAssertTrue(message?.hasPrefix("Rate limit reached for gpt-5-mini") == true)
        }
    }

    func testTransportFailuresAreNetworkErrorsAndCancellationIsNot() async throws {
        let offline = URLError(.notConnectedToInternet)
        await assertFails(.network(offline.localizedDescription)) {
            _ = try await assistant(transport: FakeTransport { _ in throw offline }).respond(to: request)
        }
        let cancelled = assistant(transport: FakeTransport { _ in throw CancellationError() })
        for operation in [{ _ = try await cancelled.respond(to: self.request) }, { _ = try await cancelled.availableModels() }] {
            do {
                try await operation()
                XCTFail("expected cancellation")
            } catch is CancellationError {}
        }
    }

    func testModelListKeepsTextModels() async throws {
        let ids = ["gpt-6-luna", "gpt-5-mini", "gpt-3.5-turbo-instruct", "gpt-4o-audio-preview", "whisper-1", "o3", "gpt-realtime", "gpt-image-1", "text-embedding-3-small"]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: ["data": ids.map { ["id": $0] }]), as: UTF8.self)
        let transport = FakeTransport { _ in .init(status: 200, body: body) }

        let models = try await assistant(transport: transport).availableModels()

        XCTAssertEqual(models, ["gpt-5-mini", "gpt-6-luna"].map { AssistModel(slug: $0, displayName: $0) })
        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.openai.com/v1/models")
        XCTAssertEqual(sent.httpMethod, "GET")
        XCTAssertEqual(sent.timeoutInterval, 20)
        XCTAssertEqual(sent.allHTTPHeaderFields, ["Authorization": "Bearer sk-1"])
    }

    func testModelListErrorsMap() async {
        await assertFails(.invalidAPIKey(provider: "OpenAI")) {
            _ = try await assistant(status: 401, body: "").availableModels()
        }
    }
}
