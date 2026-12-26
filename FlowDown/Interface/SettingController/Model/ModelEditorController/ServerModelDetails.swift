import Foundation
import os
import Storage

/// What a server's model list says about one model. A value that the list does not report stays nil.
struct ServerModelDetails: Equatable, Sendable {
    let context: ModelContextLength?
    let capabilities: [ModelCapabilities: Bool]
    let messagesThinking: CloudModel.Probe?

    init(item: [String: Any]) {
        context = [
            "loaded_context_length", // LM Studio, /api/v0/models: the length a loaded model runs with
            "context_length", // OpenRouter, gateways
            "context_window", // gateways
            "max_context_length", // LM Studio, /api/v0/models
            "max_model_len", // vLLM
            "max_input_tokens", // Anthropic
            "inputTokenLimit", // Google, /v1beta/models
        ].lazy.compactMap { (item[$0] as? Int).flatMap(ModelContextLength.init(rawValue:)) }.first

        /// An empty list says nothing: OpenRouter's routing models have empty `supported_parameters`.
        func names(_ value: Any?) -> [String]? { (value as? [String]).flatMap { $0.isEmpty ? nil : $0 } }
        // OpenRouter, then gateways.
        let inputs = names((item["architecture"] as? [String: Any])?["input_modalities"]) ?? names((item["modalities"] as? [String: Any])?["input"])
        let features = item["capabilities"] as? [String: Any]
        let anthropicImageInput = features?["image_input"] as? [String: Any]
        let thinking = features?["thinking"] as? [String: Any]
        let types = thinking?["types"] as? [String: [String: Any]]
        if thinking?["supported"] as? Bool == false { messagesThinking = .noThinking }
        else if types?["adaptive"]?["supported"] as? Bool == true { messagesThinking = .adaptive }
        else if types?["enabled"]?["supported"] as? Bool == true { messagesThinking = .enabled }
        else { messagesThinking = nil }
        let lmStudioVision = (item["type"] as? String).flatMap { ["vlm": true, "llm": false][$0] }

        var capabilities: [ModelCapabilities: Bool] = [:]
        capabilities[.visual] = inputs?.contains("image") ?? anthropicImageInput?["supported"] as? Bool ?? lmStudioVision
        capabilities[.auditory] = inputs?.contains("audio")
        capabilities[.tool] = names(item["supported_parameters"])?.contains("tools") // OpenRouter, gateways
            ?? item["tool_call"] as? Bool // gateways
            ?? names(item["capabilities"])?.contains("tool_use") // LM Studio, /api/v0/models
        capabilities[.developerRole] = item["developer_role"] as? Bool
        capabilities[.preservedThinking] = item["preserved_thinking"] as? Bool
        self.capabilities = capabilities
    }

    func apply(to model: CloudModel) {
        Self.apply(context, capabilities, to: model)
    }

    static func apply(_ context: ModelContextLength?, _ capabilities: [ModelCapabilities: Bool], to model: CloudModel) {
        if let context { model.update(\.context, to: context) }
        var merged = model.capabilities
        for (capability, isSupported) in capabilities {
            if isSupported { merged.insert(capability) } else { merged.remove(capability) }
        }
        model.update(\.capabilities, to: merged)
    }
}

extension ServerModelDetails {
    /// Everything that shapes a list request. It holds credentials: keep it in memory and out of the logs.
    struct Source: Hashable, Sendable {
        private let address: String
        private let format: CloudModel.ResponseFormat
        private let token: String
        private let headers: [String: String]

        init(model: CloudModel) {
            address = CloudModelSecretSanitizer.expandedModelListEndpoint(model.model_list_endpoint, endpoint: model.endpoint)
            format = model.response_format
            token = model.token
            headers = model.headers
        }
    }

    /// The last answer to each request, by model id.
    private static let answers = OSAllocatedUnfairLock<[Source: [String: ServerModelDetails]]>(initialState: [:])

    static func remember(answer json: Any, from source: Source) {
        let details = read(answer: json)
        answers.withLock { $0[source] = details }
    }

    static func remembered(for model: CloudModel) -> [String: ServerModelDetails] {
        let source = Source(model: model)
        return answers.withLock { $0[source] } ?? [:]
    }

    /// Finds the models in the same places as `ModelManager.scrubModel(fromDic:)`.
    static func read(answer json: Any) -> [String: ServerModelDetails] {
        let object = json as? [String: Any]
        let items = ([json] + ["data", "models", "items"].map { object?[$0] as Any }).lazy.compactMap { $0 as? [[String: Any]] }.first ?? []
        return Dictionary(items.compactMap { item in
            ["id", "name", "model"].lazy.compactMap { item[$0] as? String }.first.map { ($0, ServerModelDetails(item: item)) }
        }, uniquingKeysWith: { first, _ in first })
    }
}

extension CloudModelEditorController {
    /// Shows what a pick from the server's list changed.
    func refreshModelDetailRows() {
        guard let model = ModelManager.shared.cloudModel(identifier: identifier) else { return }
        contextInfoView?.configure(value: model.context.title)
        for (capability, view) in capabilityViews { view.boolValue = model.capabilities.contains(capability) }
    }
}
