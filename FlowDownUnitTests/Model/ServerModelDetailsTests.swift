@testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

@Suite(.serialized, .globalAppState)
struct ServerModelDetailsTests {
    struct Sample: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let answer: String
        let id: String
        let context: Int?
        let capabilities: [ModelCapabilities: Bool]
    }

    static let openRouter = #"""
    {"data": [
      {"id": "google/gemini-helium", "name": "Google: Gemini Helium", "context_length": 1048576,
       "architecture": {"modality": "text+image+file+audio+video->text", "input_modalities": ["audio", "file", "image", "text", "video"], "output_modalities": ["text"], "tokenizer": "Gemini", "instruct_type": null},
       "top_provider": {"context_length": 1048576, "max_completion_tokens": 65536, "is_moderated": false},
       "supported_parameters": ["include_reasoning", "max_tokens", "reasoning", "response_format", "seed", "tool_choice", "tools", "top_p"]},
      {"id": "openai/gpt-6.2-cyber", "name": "OpenAI: GPT-6.2 Cyber", "context_length": 1050000,
       "architecture": {"modality": "text->text", "input_modalities": ["text"], "output_modalities": ["text"], "tokenizer": "GPT", "instruct_type": null},
       "top_provider": {"context_length": 1050000, "max_completion_tokens": 128000, "is_moderated": true},
       "supported_parameters": ["include_reasoning", "max_tokens", "reasoning", "response_format", "seed", "structured_outputs"]},
      {"id": "nvidia/switchyard", "name": "NVIDIA: Switchyard", "context_length": 1000000,
       "architecture": {"modality": "text->text", "input_modalities": ["text"], "output_modalities": ["text"], "tokenizer": "Router", "instruct_type": null},
       "top_provider": {"context_length": null, "max_completion_tokens": null, "is_moderated": false}, "supported_parameters": []}
    ]}
    """#
    static let gateway = #"""
    {"object": "list", "data": [
      {"id": "vendor/vision", "object": "model", "type": "model", "created": 0, "owned_by": "vendor", "display_name": "Vision", "reasoning": true,
       "context_window": 272000, "context_length": 272000, "max_input_tokens": 272000, "max_output_tokens": 128000,
       "modalities": {"input": ["text", "image"], "output": ["text"]}, "tool_call": true, "supported_parameters": ["tools", "tool_choice", "reasoning"]},
      {"id": "group/auto", "object": "model", "type": "model", "tool_call": true}
    ]}
    """#
    static let anthropic = #"""
    {"data": [
      {"type": "model", "id": "claude-opus-5-5", "display_name": "Claude Opus 5.5", "max_input_tokens": 1000000, "max_tokens": 128000,
       "capabilities": {"image_input": {"supported": true}, "pdf_input": {"supported": true}, "thinking": {"supported": true}}},
      {"type": "model", "id": "claude-unknown", "max_input_tokens": null, "max_tokens": null, "capabilities": null}
    ], "has_more": false}
    """#
    static let google = #"""
    {"models": [{"name": "models/gemini-helium", "baseModelId": "gemini-helium", "version": "001", "displayName": "Gemini Helium",
      "inputTokenLimit": 1048576, "outputTokenLimit": 65536, "supportedGenerationMethods": ["generateContent", "countTokens"], "thinking": true}]}
    """#
    static let lmStudio = #"""
    {"object": "list", "data": [
      {"id": "gemma-3n-e4b-it-mlx", "object": "model", "type": "vlm", "state": "loaded", "max_context_length": 32768, "loaded_context_length": 4096},
      {"id": "llama-3.1-8b", "object": "model", "type": "llm", "state": "not-loaded", "max_context_length": 131072, "capabilities": ["tool_use"]}
    ]}
    """#
    static let vLLM = #"""
    {"object": "list", "data": [{"id": "Qwen/Qwen3-32B", "object": "model", "created": 1, "owned_by": "vllm", "root": "Qwen/Qwen3-32B", "parent": null, "max_model_len": 40960, "permission": []}]}
    """#

    static let samples: [Sample] = [
        .init(testDescription: "OpenRouter, everything", answer: openRouter, id: "google/gemini-helium", context: 1_048_576, capabilities: [.visual: true, .auditory: true, .tool: true]),
        .init(testDescription: "OpenRouter, text without tools", answer: openRouter, id: "openai/gpt-6.2-cyber", context: 1_050_000, capabilities: [.visual: false, .auditory: false, .tool: false]),
        .init(testDescription: "OpenRouter, no parameters listed", answer: openRouter, id: "nvidia/switchyard", context: 1_000_000, capabilities: [.visual: false, .auditory: false]),
        .init(testDescription: "gateway", answer: gateway, id: "vendor/vision", context: 272_000, capabilities: [.visual: true, .auditory: false, .tool: true]),
        .init(testDescription: "gateway, tools only", answer: gateway, id: "group/auto", context: nil, capabilities: [.tool: true]),
        .init(testDescription: "Anthropic", answer: anthropic, id: "claude-opus-5-5", context: 1_000_000, capabilities: [.visual: true]),
        .init(testDescription: "Anthropic, null values", answer: anthropic, id: "claude-unknown", context: nil, capabilities: [:]),
        .init(testDescription: "Google", answer: google, id: "models/gemini-helium", context: 1_048_576, capabilities: [:]),
        .init(testDescription: "LM Studio, loaded", answer: lmStudio, id: "gemma-3n-e4b-it-mlx", context: 4096, capabilities: [.visual: true]),
        .init(testDescription: "LM Studio, not loaded", answer: lmStudio, id: "llama-3.1-8b", context: 131_072, capabilities: [.visual: false, .tool: true]),
        .init(testDescription: "vLLM", answer: vLLM, id: "Qwen/Qwen3-32B", context: 40960, capabilities: [:]),
        .init(testDescription: "ids only", answer: #"{"data": [{"id": "gpt", "object": "model"}]}"#, id: "gpt", context: nil, capabilities: [:]),
        .init(testDescription: "a list without a wrapper", answer: #"[{"id": "m", "context_length": 9000}]"#, id: "m", context: 9000, capabilities: [:]),
    ]

    @Test(arguments: samples)
    func `reads what the list reports and nothing else`(sample: Sample) throws {
        let details = try #require(ServerModelDetails.read(answer: JSONSerialization.jsonObject(with: Data(sample.answer.utf8)))[sample.id])
        #expect(details.context?.rawValue == sample.context)
        #expect(details.capabilities == sample.capabilities)
    }

    @Test
    func `answers without details are read as empty`() throws {
        for answer in [#"{"error": {"message": "no"}}"#, #"["a", "b"]"#, #"{"data": ["a"]}"#] {
            #expect(try ServerModelDetails.read(answer: JSONSerialization.jsonObject(with: Data(answer.utf8))).isEmpty)
        }
    }

    @Test
    @MainActor
    func `picking a model from the server's list fills in only what the list reports`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        URLProtocol.registerClass(ModelListServer.self)
        defer { URLProtocol.unregisterClass(ModelListServer.self) }
        let manager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "typed-by-hand", endpoint: "https://api.\(ModelListServer.domain)/v1/chat/completions",
            context: .short_8k, capabilities: [.auditory, .developerRole],
        )
        manager.insertCloudModel(model)
        defer { manager.removeCloudModel(identifier: model.id) }
        var current: CloudModel { get throws { try #require(manager.cloudModel(identifier: model.id)) } }

        let editor = CloudModelEditorController(identifier: model.id)
        editor.loadViewIfNeeded()
        let row = ConfigurableInfoView()
        func pick(_ id: String) async throws {
            _ = await ModelTest.eventually { await MainActor.run { self.actions(in: editor.buildModelIdentifierMenu(for: model.id, view: row)).contains { $0.title == id } } }
            let menu = editor.buildModelIdentifierMenu(for: model.id, view: row)
            try #require(actions(in: menu).first { $0.title == id }).performWithSender(nil, target: nil)
        }

        // The arrival of the list changes nothing.
        _ = await ModelTest.eventually { await MainActor.run { !ServerModelDetails.remembered(for: model).isEmpty } }
        #expect(try current.context == .short_8k && current.capabilities == [.auditory, .developerRole])

        try await pick("full")
        #expect(try current.model_identifier == "full" && current.context.rawValue == 131_072)
        #expect(try current.capabilities == [.visual, .tool, .developerRole])
        #expect(row.value == "full" && editor.contextInfoView?.value == 131_072.formatted())
        #expect(editor.capabilityViews.filter(\.value.boolValue).keys.sorted { $0.rawValue < $1.rawValue } == [.developerRole, .tool, .visual])

        // A model without details keeps what was set.
        try await pick("bare")
        #expect(try current.model_identifier == "bare" && current.context.rawValue == 131_072 && current.capabilities == [.visual, .tool, .developerRole])
    }

    @Test
    @MainActor
    func `models at one address with different tokens read their own answers`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        URLProtocol.registerClass(ModelListServer.self)
        defer { URLProtocol.unregisterClass(ModelListServer.self) }
        let manager = ModelManager.shared
        let models = ["1000", "2000"].map {
            CloudModel(deviceId: Storage.deviceId, model_identifier: "m", endpoint: "https://shared.\(ModelListServer.domain)/v1/chat/completions", token: $0)
        }
        models.forEach(manager.insertCloudModel)
        defer { models.forEach { manager.removeCloudModel(identifier: $0.id) } }

        for model in models {
            await withCheckedContinuation { done in manager.fetchModelList(identifier: model.id) { _ in done.resume() } }
        }
        for (model, length) in zip(models, [1000, 2000]) {
            let current = try #require(manager.cloudModel(identifier: model.id))
            #expect(ServerModelDetails.remembered(for: current)["token-length"]?.context?.rawValue == length)
        }
    }

    @MainActor
    private func actions(in elements: [UIMenuElement]) -> [UIAction] {
        elements.flatMap { ($0 as? UIMenu).map { actions(in: $0.children) } ?? [$0 as? UIAction].compactMap(\.self) }
    }
}

private final class ModelListServer: URLProtocol {
    static let domain = "model-list.invalid"

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(domain) == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // A token that is a number comes back as the length of one model.
        let length = request.value(forHTTPHeaderField: "Authorization")?.split(separator: " ").last ?? "null"
        client?.urlProtocol(self, didLoad: Data(#"{"data": [{"id": "token-length", "context_length": \#(length)}, {"id": "bare"}, {"id": "full", "context_length": 131072, "architecture": {"input_modalities": ["text", "image"]}, "supported_parameters": ["tools"]}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
