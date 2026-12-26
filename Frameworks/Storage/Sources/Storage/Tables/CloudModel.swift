import Foundation

public final class CloudModel: Identifiable, Codable, Equatable, Hashable, TableNamed, Updatable {
    public static let tableName: String = "CloudModel"
    public var id: String { objectId }

    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = Storage.deviceId
    public package(set) var model_identifier: String = ""
    public package(set) var model_list_endpoint: String = ""
    public package(set) var creation: Date = .now
    public package(set) var modified: Date = .now
    public package(set) var removed: Bool = false
    public package(set) var endpoint: String = ""
    public package(set) var token: String = ""
    public package(set) var headers: [String: String] = [:]
    public package(set) var bodyFields: String = ""
    public package(set) var capabilities: Set<ModelCapabilities> = []
    public package(set) var context: ModelContextLength = .short_8k

    /// Deprecated legacy column; temperature is now configured in `bodyFields`.
    package var temperature_preference: ModelTemperaturePreference = .inherit {
        didSet {
            assert(temperature_preference == .inherit)
            assert(oldValue == temperature_preference)
        }
    }

    public package(set) var response_format: CloudModel.ResponseFormat = .default
    public package(set) var comment: String = ""
    public package(set) var name: String = ""

    /// A successful probe, including the Messages thinking dialect (if reported).
    public enum Probe: String, Codable, Sendable { case complete, adaptive, enabled, noThinking }
    /// Bind the result to the identity as encoded, before any Keychain hydration.
    /// Do not duplicate the endpoint (which can contain credentials) in the mark.
    struct StoredProbe: Codable {
        let result: Probe
        let identity: String

        init(_ result: Probe, endpoint: String, identifier: String) {
            self.result = result
            identity = Self.identity(endpoint, identifier)
        }

        func validated(endpoint: String, identifier: String) -> Probe? {
            identity == Self.identity(endpoint, identifier) ? result : nil
        }

        private static func identity(_ endpoint: String, _ identifier: String) -> String {
            SmallFileContentHashTracker.sha256Hex(of: Data("\(endpoint.utf8.count):\(endpoint)\(identifier)".utf8))
        }
    }

    // Keep endpoint and model_identifier as ordinary stored properties. Property observers
    // make their package-set key paths read-only to the app's Updatable implementation.
    private var probedModel: (endpoint: String, identifier: String, result: Probe)?
    public package(set) var probe: Probe? {
        get {
            guard let probedModel, probedModel.endpoint == endpoint, probedModel.identifier == model_identifier else { return nil }
            return probedModel.result
        }
        set { probedModel = newValue.map { (endpoint, model_identifier, $0) } }
    }
    public func markProbed(_ result: Probe) {
        probe = result
        markModified()
    }
    public var isProbed: Bool { probe != nil }

    public enum CodingKeys: String, CodingKey {
        case objectId, deviceId, model_identifier, model_list_endpoint, creation, endpoint, token
        case headers, bodyFields, capabilities, context, exactContext, response_format, usesMessages, probe, comment, name
        case temperature_preference, removed, modified
    }

    public init(
        deviceId: String,
        objectId: String = UUID().uuidString,
        model_identifier: String = "",
        model_list_endpoint: String = "$INFERENCE_ENDPOINT$/../../models",
        creation: Date = .init(),
        endpoint: String = "",
        token: String = "",
        headers: [String: String] = ["HTTP-Referer": "https://flowdown.ai/", "X-Title": "FlowDown"],
        bodyFields: String = "",
        context: ModelContextLength = .medium_64k,
        capabilities: Set<ModelCapabilities> = [],
        comment: String = "",
        name: String = "",
        response_format: CloudModel.ResponseFormat = .default,
    ) {
        self.deviceId = deviceId
        self.objectId = objectId
        self.model_identifier = model_identifier
        self.model_list_endpoint = model_list_endpoint
        self.creation = creation
        modified = creation
        self.endpoint = endpoint
        self.token = token
        self.headers = headers
        self.bodyFields = bodyFields
        self.capabilities = capabilities
        self.comment = comment
        self.name = name
        self.context = context
        self.response_format = response_format
    }

    public required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        objectId = try c.decodeOrDefault(.objectId, default: UUID().uuidString)
        deviceId = try c.decodeOrDefault(.deviceId, default: Storage.deviceId)
        model_identifier = try c.decodeOrDefault(.model_identifier, default: "")
        model_list_endpoint = try c.decodeOrDefault(.model_list_endpoint, default: "")
        creation = try c.decodeOrDefault(.creation, default: Date())
        modified = try c.decodeOrDefault(.modified, default: Date())
        endpoint = try c.decodeOrDefault(.endpoint, default: "")
        token = try c.decodeOrDefault(.token, default: "")
        headers = try c.decodeOrDefault(.headers, default: [:])
        bodyFields = try c.decodeOrDefault(.bodyFields, default: "")
        capabilities = Set(((try? c.decode([String].self, forKey: .capabilities)) ?? []).compactMap(ModelCapabilities.init(rawValue:)))
        context = (try? c.decode(ModelContextLength.self, forKey: .exactContext)) ?? (try? c.decode(ModelContextLength.self, forKey: .context)) ?? .short_8k
        comment = try c.decodeOrDefault(.comment, default: "")
        name = try c.decodeOrDefault(.name, default: "")
        temperature_preference = try c.decodeOrDefault(.temperature_preference, default: .inherit)
        response_format = (try? c.decode(Bool.self, forKey: .usesMessages)) == true ? .messages
            : (try? c.decode(CloudModel.ResponseFormat.self, forKey: .response_format)) ?? .default
        probe = try? c.decode(StoredProbe.self, forKey: .probe).validated(endpoint: endpoint, identifier: model_identifier)
        removed = try c.decodeOrDefault(.removed, default: false)
    }

    public func encode(to encoder: Encoder) throws {
        var file = CloudModelFile(cloudModel: self, stripSecrets: false)
        file.modifiedMs = nil
        file.hasSecret = nil
        try file.encode(to: encoder)
    }

    public static let defaultHeaders: [String: String] = ["HTTP-Referer": "https://flowdown.ai/", "X-Title": "FlowDown"]

    /// Whether a cloud model with `token` and `headers` expects a Keychain secret on another device.
    /// Keyless models (empty token and either empty headers or only FlowDown's built-in default attribution headers)
    /// return false so local gateways (Ollama, LM Studio, etc.) are never flagged as missing an API key.
    public static func expectsSecret(token: String, headers: [String: String]) -> Bool {
        if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return headers.contains { key, value in defaultHeaders[key] != value }
    }

    public func repairEmptyObjectIdIfNeeded() {
        if objectId.isEmpty { objectId = UUID().uuidString }
    }

    /// Returns an independent copy of this cloud model, optionally overriding `token` and `headers`.
    public func clone(token overrideToken: String? = nil, headers overrideHeaders: [String: String]? = nil) -> CloudModel {
        let copy = CloudModel(
            deviceId: deviceId,
            objectId: objectId,
            model_identifier: model_identifier,
            model_list_endpoint: model_list_endpoint,
            creation: creation,
            endpoint: endpoint,
            token: overrideToken ?? token,
            headers: overrideHeaders ?? headers,
            bodyFields: bodyFields,
            context: context,
            capabilities: capabilities,
            comment: comment,
            name: name,
            response_format: response_format,
        )
        copy.modified = modified
        copy.probe = probe
        copy.removed = removed
        return copy
    }

    public func markModified(_ date: Date = .now) {
        if probe == nil { probedModel = nil }
        modified = date
    }

    public static func == (lhs: CloudModel, rhs: CloudModel) -> Bool { lhs.hashValue == rhs.hashValue }

    public func hash(into hasher: inout Hasher) {
        hasher.combineAll(
            objectId, deviceId, model_identifier, model_list_endpoint, creation, modified,
            endpoint, token, headers, bodyFields, capabilities, context, response_format, probe, comment, name, removed,
        )
    }
}

public extension CloudModel {
    enum ResponseFormat: String, CaseIterable, Codable, Sendable {
        case chatCompletions
        case responses
        case messages

        public static let `default`: CloudModel.ResponseFormat = .chatCompletions
    }
}
