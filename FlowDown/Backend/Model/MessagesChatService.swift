import ChatClientKit
import Foundation
import KWWKAI
import Storage

/// The configured URL is the *complete* endpoint. Don't let the provider append /v1/messages,
/// discard a gateway's query, or fall back to another host. Respect user overrides before choosing a thinking budget.
struct MessagesTransport: HTTPClient {
    static let api = "anthropic-messages"
    let client: any HTTPClient
    let endpoint: URL
    let extraHeaders: [String: String]
    let bodyFields: String
    var thinking: CloudModel.Probe = .complete

    func stream(url _: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        var headers = headers
        for (key, value) in extraHeaders {
            headers = headers.filter { $0.key.caseInsensitiveCompare(key) != .orderedSame }
            headers[key] = value
        }
        var json = try JSONDecoder().decode([String: JSONValue].self, from: body ?? Data())
        if let fields = try? JSONDecoder().decode([String: JSONValue].self, from: Data(bodyFields.utf8)) {
            json.merge(fields) { _, new in new }
        }
        if json["thinking"] == nil {
            switch thinking {
            case .adaptive: json["thinking"] = ["type": "adaptive", "display": "summarized"]
            case .enabled:
                // Extended thinking needs at least 1024 tokens and must leave room for an answer.
                let budget = 1024
                if case let .int(limit) = json["max_tokens"], limit > budget {
                    json["thinking"] = ["type": "enabled", "budget_tokens": .int(budget), "display": "summarized"]
                }
            case .complete, .noThinking: break
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try await client.stream(url: endpoint, method: method, headers: headers, body: encoder.encode(json), cancellation: cancellation)
    }
}

/// Non-conversation requests (including the translation extension) use the same Messages
/// encoder, streaming parser and error handling as the conversation agent.
final class MessagesChatService: ChatService {
    let errorCollector = ErrorCollector.new()
    private let provider: AnthropicProvider
    private let model: KWWKAI.Model
    private let toolDelta: (@Sendable (ToolRequest) async -> Void)?

    init(_ cloud: CloudModel, client: any HTTPClient = URLSessionHTTPClient(redirects: .never, compressRequestBodies: false),
         toolDelta: (@Sendable (ToolRequest) async -> Void)? = nil) throws {
        guard let url = URL(string: cloud.endpoint), url.host != nil else { throw URLError(.badURL) }
        let transport = MessagesTransport(client: client, endpoint: url, extraHeaders: cloud.headers, bodyFields: cloud.bodyFields)
        provider = AnthropicProvider(client: transport, defaultAPIKey: cloud.token.isEmpty ? nil : cloud.token)
        var compat = ModelCompat()
        compat.forceAdaptiveThinking = true
        model = KWWKAI.Model(id: cloud.model_identifier, name: cloud.model_identifier, api: MessagesTransport.api,
                             provider: "fd.\(cloud.id)", baseURL: cloud.endpoint, input: [.text, .image], compat: compat)
        self.toolDelta = toolDelta
    }

    func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        try await streamingChat(body: body, onToolDelta: nil)
    }

    func streamingChat(body: ChatRequestBody, onToolDelta: (@Sendable (ToolRequest) -> Void)?) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        try Task.checkCancellation()
        let cancellation = CancellationHandle()
        var options = StreamOptions(maxTokens: body.maxCompletionTokens, cacheRetention: CacheRetention.none, cancellation: cancellation)
        switch body.toolChoice {
        case .required: options.toolChoice = .required
        case let .function(name): options.toolChoice = .tool(name: name)
        default: break
        }
        let stream = provider.stream(model: model, context: try context(body), options: options)
        return AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
            let task = Task {
                do {
                    var arguments: [String: String] = [:]
                    for await event in stream {
                        try Task.checkCancellation()
                        switch event {
                        case let .textDelta(_, text, _): continuation.yield(.text(text))
                        case let .thinkingDelta(_, text, _): continuation.yield(.reasoning(text))
                        case let .toolCallDelta(index, text, partial):
                            guard partial.content.indices.contains(index), case let .toolCall(call) = partial.content[index] else { continue }
                            let delta = ToolRequest(id: call.id, name: call.name, args: text)
                            if let onToolDelta {
                                arguments[call.id, default: ""] += text
                                onToolDelta(.init(id: call.id, name: call.name, args: arguments[call.id] ?? ""))
                            }
                            await toolDelta?(delta)
                        case let .toolCallEnd(_, call, _):
                            guard call.unparsedArguments == nil else { throw URLError(.cannotParseResponse) }
                            let args = try JSONEncoder().encode(call.arguments)
                            continuation.yield(.tool(ToolRequest(id: call.id, name: call.name, args: String(decoding: args, as: UTF8.self))))
                        case let .error(reason, reply):
                            if reason == .aborted { throw CancellationError() }
                            throw NSError(domain: MessagesTransport.api, code: reply.failure?.httpStatus ?? -1,
                                          userInfo: [NSLocalizedDescriptionKey: reply.errorMessage ?? URLError(.badServerResponse).localizedDescription])
                        default: break
                        }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in
                cancellation.cancel()
                task.cancel()
            }
        })
    }

    private func context(_ body: ChatRequestBody) throws -> KWWKAI.Context {
        func text(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
            switch content {
            case let .text(value): value
            case let .parts(parts): parts.joined(separator: "\n")
            }
        }
        var system: [String] = []
        var messages: [KWWKAI.Message] = []
        for message in body.messages {
            switch message {
            case let .system(content, _), let .developer(content, _): system.append(text(content))
            case let .user(content, _): messages.append(.user(.init(content: KWWKToolConversion.userBlocks(content))))
            case let .assistant(content, calls, _):
                var blocks: [AssistantBlock] = content.map { [.text(.init(text: text($0)))] } ?? []
                for call in calls ?? [] {
                    let args = try JSONDecoder().decode(JSONValue.self, from: Data((call.function.arguments ?? "{}").utf8))
                    blocks.append(.toolCall(.init(id: call.id, name: call.function.name, arguments: args)))
                }
                messages.append(.assistant(.init(content: blocks, api: model.api, provider: model.provider, model: model.id)))
            case let .tool(content, id):
                messages.append(.toolResult(.init(toolCallId: id, toolName: "", content: [.text(.init(text: text(content)))])))
            }
        }
        return .init(systemPrompt: system.joined(separator: "\n\n"), messages: messages, tools: body.tools.map(KWWKToolConversion.tools))
    }
}
