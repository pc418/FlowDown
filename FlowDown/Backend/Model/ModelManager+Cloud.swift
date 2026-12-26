import Foundation
import Storage

protocol ModelDescribing {
    var model_identifier: String { get }
    var capabilities: Set<ModelCapabilities> { get }
    var inferenceHost: String { get }
}

extension ModelDescribing {
    var scopeIdentifier: String {
        model_identifier.contains("/") ? (model_identifier.components(separatedBy: "/").first ?? "") : ""
    }

    var auxiliaryIdentifier: String {
        "@\(inferenceHost)\(scopeIdentifier.isEmpty ? "" : "@\(scopeIdentifier)")"
    }

    var tags: [String] {
        ([auxiliaryIdentifier] + ModelCapabilities.allCases.filter { capabilities.contains($0) }.map { String(localized: $0.title) }).filter { !$0.isEmpty }
    }

    var scopelessModelName: String {
        var ret = model_identifier
        if !scopeIdentifier.isEmpty, ret.hasPrefix(scopeIdentifier + "/") { ret.removeFirst(scopeIdentifier.count + 1) }
        return ret.isEmpty ? String(localized: "Not Configured") : ret
    }
}

extension LocalModel: ModelDescribing {
    var inferenceHost: String { "localhost" }
}

extension CloudModel: ModelDescribing {
    var inferenceHost: String { URL(string: endpoint)?.host ?? "" }
    var modelDisplayName: String { name.isEmpty ? scopelessModelName : name }
    var modelFullName: String { [model_identifier, URL(string: endpoint)?.host].compactMap(\.self).joined(separator: "@") }
}

extension CloudModel.ResponseFormat {
    var defaultModelListEndpoint: String { self == .chatCompletions ? "$INFERENCE_ENDPOINT$/../../models" : "$INFERENCE_ENDPOINT$/../models" }
    var localizedTitle: String {
        switch self {
        case .chatCompletions: String(localized: "Completions Format")
        case .responses: String(localized: "Responses Format")
        case .messages: String(localized: "Messages Format")
        }
    }
    var localizedDescription: String {
        if self == .messages { return "Anthropic " + localizedTitle + " (POST /v1/messages)" }
        return self == .chatCompletions
            ? String(localized: "Use OpenAI-compatible chat completions.") + " (POST /v1/chat/completions)"
            : String(localized: "Use OpenAI-compatible chat response format.") + " (POST /v1/responses)"
    }

    func authenticate(_ request: inout URLRequest, token: String) {
        if self == .messages {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "x-api-key") }
        } else if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    static func inferredFormat(fromEndpoint endpoint: String) -> CloudModel.ResponseFormat? {
        var normalized = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let index = normalized.firstIndex(of: "#") { normalized = String(normalized[..<index]) }
        if let index = normalized.firstIndex(of: "?") { normalized = String(normalized[..<index]) }
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.last == "/" { normalized.removeLast() }
        guard !normalized.isEmpty else { return nil }
        return allCases.first { normalized.hasSuffix($0.pathSuffix) }
    }

    /// A known full route can change dialect without losing a gateway prefix or query.
    /// An arbitrary path belongs to the user and must not be guessed from the host.
    func endpoint(from address: String) -> String {
        guard var parts = URLComponents(string: address) else { return address }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if let old = Self.inferredFormat(fromEndpoint: path) { path.removeLast(old.pathSuffix.count) }
        else if path.isEmpty { path = "/v1" }
        else if !path.hasSuffix("/v1") { return address }
        parts.percentEncodedPath = path + pathSuffix
        return parts.string ?? address
    }

    static func listURL(_ template: String, endpoint: String) -> URL? {
        if Self.allCases.contains(where: { $0.defaultModelListEndpoint == template }),
           var parts = URLComponents(string: endpoint), let format = Self.inferredFormat(fromEndpoint: endpoint) {
            var path = parts.percentEncodedPath
            while path.hasSuffix("/") { path.removeLast() }
            parts.percentEncodedPath = String(path.dropLast(format.pathSuffix.count)) + "/models"
            return parts.url
        }
        return URL(string: CloudModelSecretSanitizer.expandedModelListEndpoint(template, endpoint: endpoint))?.standardized
    }

    var pathSuffix: String {
        switch self {
        case .chatCompletions: "/chat/completions"
        case .responses: "/responses"
        case .messages: "/messages"
        }
    }
}

extension ModelManager {
    func scanCloudModels() -> [CloudModel] {
        scanCloudModelsInDataArea()
    }

    func newCloudModel() -> CloudModel {
        newCloudModel(profile: CloudModel(deviceId: Storage.deviceId))
    }

    func newCloudModel(profile: CloudModel) -> CloudModel {
        profile.update(\.objectId, to: UUID().uuidString)
        insertCloudModel(profile)
        Task { @MainActor in probes.added(profile.id) }
        return profile
    }

    func insertCloudModel(_ model: CloudModel) {
        saveCloudModelInDataArea(model)
    }

    func cloudModel(identifier: CloudModelIdentifier?) -> CloudModel? {
        guard let identifier else { return nil }
        return cloudModelInDataArea(identifier: identifier)
    }

    func removeCloudModel(identifier: CloudModelIdentifier) {
        Task { @MainActor in probes.cancel(identifier) }
        removeCloudModelInDataArea(identifier: identifier)
    }

    func editCloudModel(
        identifier: CloudModelIdentifier?,
        updatesSecrets: Bool = false,
        block: @escaping (inout CloudModel) -> Void,
    ) {
        guard let identifier else { return }
        editCloudModelInDataArea(identifier: identifier, updatesSecrets: updatesSecrets, block: block)
        Task { @MainActor in probes.edited(identifier) }
    }

    func fetchModelList(identifier: CloudModelIdentifier?, block: @escaping ([String]) -> Void) {
        guard let model = cloudModel(identifier: identifier) else { return block([]) }
        if isMissingSecret(forCloudModel: model.id) { return block([]) }
        guard !model.endpoint.isEmpty || !model.model_list_endpoint.contains("$INFERENCE_ENDPOINT$") else { return block([]) }
        // An address whose server cannot be told was not compared with the bound one, so it gets no key.
        guard let url = CloudModel.ResponseFormat.listURL(model.model_list_endpoint, endpoint: model.endpoint),
              CloudModelSecretSanitizer.normalizedEndpointOrigin(of: url.absoluteString) != nil else { return block([]) }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        model.response_format.authenticate(&request, token: model.token)
        for (key, value) in model.headers { request.setValue(value, forHTTPHeaderField: key) }
        let source = ServerModelDetails.Source(model: model)

        let modelID = model.id
        let deliver: ([String]) -> Void = { input in Task { @MainActor in block(input) } }
        let session = model.response_format == .messages ? ProbeSession.shared : URLSession.shared
        session.dataTask(with: request) { data, response, error in
            if let error {
                Logger.network.errorFile("[fetchModelList] request error for model \(modelID): \(error.logCode)")
                return deliver([])
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                Logger.network.errorFile("[fetchModelList] non-200 status: \(http.statusCode) for model \(modelID)")
            }
            guard let data else { return deliver([]) }
            guard let json = try? JSONSerialization.jsonObject(with: data) else {
                Logger.network.errorFile("[fetchModelList] non-JSON response (\(data.count) bytes) for model \(modelID)")
                return deliver([])
            }
            ServerModelDetails.remember(answer: json, from: source)
            deliver(self.scrubModel(fromDic: json).sorted())
        }.resume()
    }

    private func scrubModel(fromDic dic: Any) -> [String] {
        func extract(_ value: Any, keys: [String]) -> [String]? {
            if let strings = value as? [String] { return strings }
            return (value as? [[String: Any]])?.compactMap { item in keys.lazy.compactMap { item[$0] as? String }.first }
        }
        if let dict = dic as? [String: Any] {
            for (field, keys) in [("data", ["id"]), ("models", ["id", "name", "model"]), ("items", ["id", "name"])] {
                if let value = dict[field], let result = extract(value, keys: keys) { return result }
            }
            return []
        }
        return extract(dic, keys: ["id", "name"]) ?? []
    }

    func importCloudModel(at url: URL) throws -> CloudModel {
        if let area = dataAreaForCloudModels {
            if case let .readOnly(version) = area.access {
                throw DataAreaError.readOnly(path: area.modelsURL.path, formatVersion: version)
            }
        } else if FDConvSession.rootState() != .opening {
            throw CocoaError(.fileWriteNoPermission)
        }
        let model = try PropertyListDecoder().decode(CloudModel.self, from: Data(contentsOf: url))
        let now = dateProvider()
        model.update(\.deviceId, to: Storage.deviceId)
        model.update(\.objectId, to: UUID().uuidString)
        model.update(\.removed, to: false)
        model.update(\.creation, to: now)
        model.update(\.modified, to: now)
        insertCloudModel(model)
        return model
    }
}
