import ChatClientKit
@testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct MessagesTests {
    private static let call = events([
        #"{"type":"message_start","message":{"usage":{"input_tokens":2,"cache_creation_input_tokens":6000}}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Look"}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"signed"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"opaque"}}"#,
        #"{"type":"content_block_stop","index":1}"#,
        #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_a","name":"echo","input":{}}}"#,
        #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"n\":42}"}}"#,
        #"{"type":"content_block_stop","index":2}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":40}}"#,
        #"{"type":"message_stop"}"#,
    ])
    private static let answer = events([
        #"{"type":"message_start","message":{"usage":{"input_tokens":3,"cache_read_input_tokens":6000}}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Done"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}"#,
        #"{"type":"message_stop"}"#,
    ])
    private static func events(_ lines: [String]) -> Data { Data(lines.map { "data: \($0)\n\n" }.joined().utf8) }

    @Test @MainActor
    func `the tool loop replays signed blocks and a cacheable prefix without the OpenAI thinking switch`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let client = KWWKScriptedHTTPClient([Self.call, Self.answer])
        var model = KWWKModelFactory.Configuration(identifier: "model", endpoint: "https://api.anthropic.com/v1/messages", capabilities: [.tool], responseFormat: .messages)
        model.probe = .adaptive
        let bridge = KWWKToolBridgeTests.bridge([KWWKToolBridgeTests.echo])
        let registry = try await KWWKModelFactory.registry(model, tools: bridge.definitions, client: client)
        var options = KWWKModelFactory.agentOptions(model, registry: registry, systemPrompt: "", messages: [], tools: [])
        bridge.install(into: &options)
        let agent = Agent(options: options)
        try await agent.prompt(String(repeating: "word ", count: 6000))
        try #require(client.bodies.count == 2)
        let first = KWWKBridgeTests.object(client.bodies[0])
        #expect((first["thinking"] as? [String: String])?["type"] == "adaptive")
        #expect((first["thinking"] as? [String: String])?["display"] == "summarized")
        typealias Object = [String: Any]
        let before = try #require(KWWKBridgeTests.messages(client.bodies[0]).first?["content"] as? [Object])
        #expect((before.last?["cache_control"] as? [String: String])?["type"] == "ephemeral")
        let next = KWWKBridgeTests.messages(client.bodies[1])
        try #require(next.count == 3)
        let prefix = try #require(next[0]["content"] as? [Object])
        #expect(before.first?["text"] as? String == prefix.first?["text"] as? String)
        let blocks = try #require(next[1]["content"] as? [Object])
        try #require(blocks.count == 3)
        #expect(blocks[0]["signature"] as? String == "signed" && blocks[1]["data"] as? String == "opaque")
        #expect(blocks[2]["id"] as? String == "toolu_a" && (next[2]["content"] as? [Object])?.first?["tool_use_id"] as? String == "toolu_a")
        guard case let .assistant(reply) = agent.state.messages.last else {
            Issue.record("No answer")
            return
        }
        #expect(reply.usage.cacheRead == 6000 && reply.content == [.text(.init(text: "Done"))])
    }

    @Test @MainActor
    func `reopening the conversation preserves the signed tool turn and the entire cached prefix`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let script = FDConvSessionTests.Script([Self.call, Self.answer, Self.answer].map { .stream([String(decoding: $0, as: UTF8.self)]) })
        try await FDConvSessionTests.run(tools: [KWWKToolBridgeTests.echo], dynamicInfo: true, script: script) { h in
            ModelManager.shared.editCloudModel(identifier: h.modelID) {
                $0.update(\.response_format, to: .messages)
                $0.update(\.endpoint, to: "https://example.invalid/v1/messages")
            }
            try await h.sendAndWait(String(repeating: "long ", count: 6000), tools: true)
            try #require(script.bodies.count == 2)
            await h.reopen()
            #expect(h.records.contains { $0.contains("thinking[Look") })
            try await h.sendAndWait("Next", tools: true)
            try #require(script.bodies.count == 3)
            typealias Object = [String: Any]
            let live = KWWKBridgeTests.object(script.bodies[1])
            let later = KWWKBridgeTests.object(script.bodies[2])
            for key in ["tools", "system"] {
                #expect(KWWKWireComparison.canonical(live[key]) == KWWKWireComparison.canonical(later[key]))
            }
            let before = KWWKBridgeTests.messages(script.bodies[1])
            let after = KWWKBridgeTests.messages(script.bodies[2])
            try #require(before.count == 3 && after.count == 5)
            for i in before.indices {
                var blocks = try #require(before[i]["content"] as? [Object])
                for j in blocks.indices { blocks[j].removeValue(forKey: "cache_control") }
                #expect(KWWKWireComparison.canonical(blocks) == KWWKWireComparison.canonical(after[i]["content"]))
            }
        }
    }

    @Test
    func `messages sends native pictures and configured endpoint headers and body`() async throws {
        let endpoint = "https://example.invalid/custom/messages?version=2"
        let config = KWWKModelFactory.Configuration(identifier: "m", endpoint: endpoint, token: "fake", headers: ["X-Extra": "yes"], bodyFields: #"{"max_tokens":1234}"#, capabilities: [.visual], responseFormat: .messages)
        let user = KWWKAI.UserMessage(content: [.image(.init(data: "YQ==", mimeType: "image/png"))])
        let request = try await KWWKSend.capture(config, context: .init(messages: [.user(user)]), tools: nil)
        let headers = KWWKModelsTests.lowercased(request.headers)
        #expect(request.url.absoluteString == endpoint && headers["x-api-key"] == "fake" && headers["x-extra"] == "yes" && headers["anthropic-version"] == "2023-06-01")
        #expect(KWWKBridgeTests.object(request.body)["max_tokens"] as? Int == 1234)
        let parts = try #require(KWWKBridgeTests.messages(request.body).first?["content"] as? [[String: Any]])
        #expect((parts.first?["source"] as? [String: String])?["media_type"] == "image/png")
    }

    @Test
    func `shared client streams reasoning, tool arguments and text, incomplete streams fail`() async throws {
        let cloud = CloudModel(deviceId: "d", model_identifier: "m", endpoint: "https://example.invalid/v1/messages", response_format: .messages)
        let client = KWWKScriptedHTTPClient([Self.call, Self.answer, Data()])
        let service = try MessagesChatService(cloud, client: client)
        let body = ChatRequestBody(messages: [.system(content: .text("System")), .user(content: .text("Input"))])
        let response = try await service.chat(body: body)
        #expect(response.reasoning == "Look" && response.tools.first?.args == #"{"n":42}"#)
        #expect(try await service.chat(body: body).text == "Done")
        await #expect(throws: Error.self) { try await service.chat(body: body) }
    }

    @Test
    func `the shared client surfaces the server error instead of an empty success`() async throws {
        let model = CloudModel(deviceId: "d", model_identifier: "m", endpoint: "https://example.invalid/v1/messages", response_format: .messages)
        let client = FDConvSessionTests.Script([.status(400, #"{"type":"error","error":{"type":"invalid_request_error","message":"bad input"}}"#)])
        let service = try MessagesChatService(model, client: client)
        do {
            _ = try await service.chat(body: .init(messages: [.user(content: .text("Input"))]))
            Issue.record("Expected a failed request")
        } catch { #expect(error.localizedDescription.contains("bad input")) }
    }

    @Test
    func `upstream fields remain readable on disk and in exports`() throws {
        let model = CloudModel(deviceId: "d", context: try #require(.init(rawValue: 131_072)), response_format: .messages)
        let encoder = PropertyListEncoder()
        for data in try [encoder.encode(model), encoder.encode(CloudModelFile(cloudModel: model))] {
            let fields = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            #expect(fields["response_format"] as? String == "chatCompletions" && fields["context"] as? Int == 100_000)
            let decoded = try PropertyListDecoder().decode(CloudModel.self, from: data)
            #expect(decoded.response_format == .messages && decoded.context.rawValue == 131_072)
            let file = try PropertyListDecoder().decode(CloudModelFile.self, from: data)
            #expect(file.response_format == .messages && file.context == model.context)
        }
        let damaged = Data(#"{"objectId":"m","response_format":"future","context":0,"usesMessages":"wrong","capabilities":["visual","other"]}"#.utf8)
        let decoded = try JSONDecoder().decode(CloudModel.self, from: damaged)
        #expect(decoded.capabilities == [.visual] && decoded.response_format == .default && decoded.context == .short_8k)
    }

    @Test
    func unprobedMessagesDoesNotAssumeAdaptiveThinking() async throws {
        let cloud = CloudModel(deviceId: "test", model_identifier: "claude-haiku-4-5", endpoint: "https://api.anthropic.com/v1/messages")
        cloud.update(\.response_format, to: .messages)
        let request = try await KWWKSend.capture(.init(cloud), context: .init(messages: [.user(.init(text: "Input"))]), tools: nil)
        #expect(KWWKBridgeTests.object(request.body)["thinking"] == nil)
        cloud.update(\.bodyFields, to: #"{"thinking":{"type":"disabled"}}"#)
        let explicit = try await KWWKSend.capture(.init(cloud), context: .init(messages: [.user(.init(text: "Input"))]), tools: nil)
        #expect((KWWKBridgeTests.object(explicit.body)["thinking"] as? [String: String])?["type"] == "disabled")
    }

    @Test
    func automaticThinkingRespectsOutputLimit() async throws {
        let cloud = CloudModel(deviceId: "test", model_identifier: "model", endpoint: "https://example.invalid/v1/messages", response_format: .messages)
        cloud.markProbed(.enabled)
        let context = KWWKAI.Context(messages: [.user(.init(text: "Input"))])
        let limits: [(ModelContextLength, String, Int)] = [
            (.short_4k, "", 1000),
            (.medium_64k, #"{"max_tokens":512}"#, 512),
            (.medium_64k, #"{"max_tokens":1024}"#, 1024),
            (.medium_64k, #"{"max_tokens":2048}"#, 2048),
        ]
        for (length, fields, limit) in limits {
            cloud.update(\.context, to: length)
            cloud.update(\.bodyFields, to: fields)
            let request = try await KWWKSend.capture(.init(cloud), context: context, tools: nil)
            let json = KWWKBridgeTests.object(request.body)
            #expect(json["max_tokens"] as? Int == limit)
            if limit > 1024 {
                #expect((json["thinking"] as? [String: Any])?["budget_tokens"] as? Int == 1024)
            } else {
                #expect(json["thinking"] == nil)
            }
        }
        cloud.update(\.bodyFields, to: #"{"max_tokens":2048,"thinking":{"type":"disabled"}}"#)
        let explicit = try await KWWKSend.capture(.init(cloud), context: context, tools: nil)
        #expect((KWWKBridgeTests.object(explicit.body)["thinking"] as? [String: String])?["type"] == "disabled")
    }

    @Test
    func malformedToolInputIsNotAnEmptyObject() async throws {
        let cloud = CloudModel(deviceId: "test", model_identifier: "model", endpoint: "https://example.invalid/v1/messages", response_format: .messages)
        let truncated = String(decoding: Self.call, as: UTF8.self).replacingOccurrences(of: "42}", with: "42")
        let client = KWWKScriptedHTTPClient([Data(truncated.utf8)])
        let service = try MessagesChatService(cloud, client: client)
        let body = ChatRequestBody(messages: [.user(content: .text("Input"))])
        await #expect(throws: Error.self) { try await service.chat(body: body) }
    }
}
