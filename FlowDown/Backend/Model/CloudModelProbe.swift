import Foundation
import Storage

/// No redirects, cookies, cached credentials, request logger or user-supplied body fields.
/// The headers of the model do go along: a gateway may let nobody in without them.
final class ProbeSession: NSObject, URLSessionTaskDelegate {
    static let shared: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: ProbeSession(), delegateQueue: nil)
    }()

    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A probe collects evidence, never edits a model. Only a complete run may be applied.
@MainActor
struct CloudModelProbe {
    typealias Format = CloudModel.ResponseFormat
    typealias Object = [String: Any]
    typealias Send = (URLRequest) async throws -> (Data, Int)
    enum Failure: Error, Equatable { case invalidAddress, unavailable, authentication, quota, timeout, network, server(Int), unknownFormat, changed, save }

    struct Report: Sendable {
        let format: Format
        let endpoint: String
        var context: ModelContextLength?
        /// Missing means unknown, not off.
        var capabilities: [ModelCapabilities: Bool]
        var mark: CloudModel.Probe

        func apply(to model: CloudModel) {
            model.update(\.endpoint, to: endpoint)
            if Format.allCases.contains(where: { $0.defaultModelListEndpoint == model.model_list_endpoint }) {
                model.update(\.model_list_endpoint, to: format.defaultModelListEndpoint)
            }
            model.update(\.response_format, to: format)
            ServerModelDetails.apply(context, capabilities, to: model)
            model.markProbed(mark)
        }
    }

    let model: CloudModel
    var send: Send = { request in
        let (data, response) = try await ProbeSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        return (data, http.statusCode)
    }
    var selectedDetails: ServerModelDetails?
    var picture: () -> ProbeMedia.Challenge? = { ProbeMedia.picture() }
    var sound: () async -> ProbeMedia.Challenge? = { await ProbeMedia.sound() }

    private static let ping = "Reply with OK."
    private static let tool = "Call get_code and answer with the code it returns."
    private static let image = "Which number is in the picture? Answer with the digits only."
    private static let audio = "Which number is spoken in the recording? Answer with the digits only."

    private struct Route {
        let url: URL
        let format: Format
        var limit: String {
            switch format {
            case .chatCompletions: "max_completion_tokens"
            case .responses: "max_output_tokens"
            case .messages: "max_tokens"
            }
        }
        var legacyLimit = false
    }

    private struct Reply {
        let json: Object
        let rejection: String?
        var text: String?
        var called = false
        var reasoning: String?
        var incomplete = false
        var recognized: Bool { text?.isEmpty == false || called || reasoning?.isEmpty == false || incomplete }

        init(_ json: Object, rejection: String?, format: Format) {
            self.json = json
            self.rejection = rejection
            guard rejection == nil else { return }
            switch format {
            case .chatCompletions:
                guard let choice = (json["choices"] as? [Object])?.first, let message = choice["message"] as? Object else { return }
                text = message["content"] as? String
                reasoning = message["reasoning_content"] as? String
                incomplete = choice["finish_reason"] as? String == "length"
                called = (message["tool_calls"] as? [Object])?.contains { call in
                    (call["function"] as? Object)?["name"] as? String == "get_code"
                } == true
            case .responses:
                guard let output = json["output"] as? [Object] else { return }
                incomplete = json["status"] as? String == "incomplete"
                text = output.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["text"] as? String }.joined()
                called = output.contains { $0["type"] as? String == "function_call" && $0["name"] as? String == "get_code" }
            case .messages:
                guard let blocks = json["content"] as? [Object], json["type"] as? String == "message" else { return }
                incomplete = json["stop_reason"] as? String == "max_tokens"
                text = blocks.compactMap { $0["text"] as? String }.joined()
                called = blocks.contains { $0["type"] as? String == "tool_use" && $0["name"] as? String == "get_code" }
                reasoning = blocks.first { $0["type"] as? String == "thinking" }?["signature"] as? String
            }
        }
    }

    private func request(_ route: Route, body: Object? = nil) async throws -> Reply {
        try Task.checkCancellation()
        guard ["https", "http"].contains(route.url.scheme?.lowercased() ?? ""), route.url.user == nil, route.url.password == nil,
              let origin = CloudModelSecretSanitizer.normalizedEndpointOrigin(of: model.endpoint),
              CloudModelSecretSanitizer.normalizedEndpointOrigin(of: route.url.absoluteString) == origin else { throw Failure.invalidAddress }
        var request = URLRequest(url: route.url, timeoutInterval: 12)
        route.format.authenticate(&request, token: model.token)
        for (key, value) in model.headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, status) = try await send(request)
        try Task.checkCancellation()
        let value = try? JSONSerialization.jsonObject(with: data)
        let json = value as? Object ?? ["data": value as? [Object] ?? []]
        let error = json["error"] as? Object
        let failed = !(200...299).contains(status) || error != nil || json["error"] is String || json["status"] as? String == "failed"
        if failed {
            // Inspect only failures, never return or log a server string (it can echo credentials).
            let detail = String(decoding: data.prefix(8192), as: UTF8.self).lowercased()
            let code = detail.replacingOccurrences(of: " ", with: "_")
            if [401, 403].contains(status) || ["authentication", "unauthorized", "invalid_api_key", "incorrect_api_key", "invalid_token"].contains(where: code.contains) { throw Failure.authentication }
            if [402, 429].contains(status) || ["quota", "credit", "billing", "rate_limit", "rate limit", "balance"].contains(where: detail.contains) { throw Failure.quota }
            if [408, 504].contains(status) || detail.contains("timeout") { throw Failure.timeout }
            guard [400, 404, 405, 415, 422].contains(status) else { throw Failure.server(status) }
            return Reply(json, rejection: detail, format: route.format)
        }
        return Reply(json, rejection: nil, format: route.format)
    }

    /// A full endpoint, a versioned base or a bare host. Preserve a gateway's prefix and query;
    /// never take a URL from the response. A custom full path is tried unchanged.
    private func routes() throws -> [Route] {
        guard let host = URLComponents(string: model.endpoint)?.host, !host.isEmpty else { throw Failure.invalidAddress }
        let known = Format.inferredFormat(fromEndpoint: model.endpoint)
        let preferred: Format = host.lowercased() == "api.anthropic.com" ? .messages : known ?? model.response_format
        return try ([preferred] + Format.allCases.filter { $0 != preferred }).map { format in
            guard let url = URL(string: format.endpoint(from: model.endpoint)) else { throw Failure.invalidAddress }
            return Route(url: url, format: format)
        }
    }

    private func list(_ route: Route) async throws -> ServerModelDetails? {
        let template = model.model_list_endpoint
        guard !template.isEmpty else { return nil }
        let url = Format.listURL(template, endpoint: route.url.absoluteString)
        guard let url, CloudModelSecretSanitizer.normalizedEndpointOrigin(of: url.absoluteString) == CloudModelSecretSanitizer.normalizedEndpointOrigin(of: model.endpoint) else { return nil }
        let reply = try await request(Route(url: url, format: route.format))
        guard reply.rejection == nil else { return nil }
        return ServerModelDetails.read(answer: reply.json)[model.model_identifier]
    }

    private enum Trial { case basic, developer, picture(Data), sound(Data), tool, thinking(String), adaptive, context }

    private func ask(_ route: Route, _ trial: Trial) async throws -> Reply {
        let format = route.format
        let responses = format == .responses
        let limit = route.legacyLimit ? "max_tokens" : route.limit
        var body: Object = ["model": model.model_identifier, limit: 64, "stream": false]
        var message: Object = ["role": "user", "content": Self.ping]
        var history: [Object] = []
        switch trial {
        case .basic: break
        case .developer: history.append(["role": "developer", "content": Self.ping])
        case let .picture(data):
            let encoded = data.base64EncodedString()
            let url = "data:image/png;base64," + encoded
            let image: Object = switch format {
            case .messages: ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": encoded]]
            case .responses: ["type": "input_image", "image_url": url]
            case .chatCompletions: ["type": "image_url", "image_url": ["url": url]]
            }
            message["content"] = [["type": responses ? "input_text" : "text", "text": Self.image], image]
        case let .sound(data):
            let audio: Object = ["type": "input_audio", "input_audio": ["format": "wav", "data": data.base64EncodedString()]]
            message["content"] = [["type": responses ? "input_text" : "text", "text": Self.audio], audio]
        case .tool:
            message["content"] = Self.tool
            var tool: Object = ["name": "get_code", "description": "Returns the code."]
            tool[format == .messages ? "input_schema" : "parameters"] = ["type": "object", "properties": Object()] as Object
            if responses { tool["type"] = "function" }
            if format == .chatCompletions { tool = ["type": "function", "function": tool] }
            body["tools"] = [tool]
        case let .thinking(reasoning):
            history = [message, ["role": "assistant", "content": Self.ping, "reasoning_content": reasoning]]
        case .adaptive: body["thinking"] = ["type": "adaptive", "display": "summarized"]
        case .context:
            // Ask for no output. A negative limit can mean unlimited on local servers.
            body[limit] = 0
        }
        body[responses ? "input" : "messages"] = history + [message]
        return try await request(route, body: body)
    }

    static func contextLimit(_ rejection: String?) -> ModelContextLength? {
        // A requested length or the amount by which it exceeded the limit is not a capacity.
        let context = #"context[_ ](?:length|window|size)"#
        let label = #"\b(?:max(?:imum)?[_ ](?:\#(context)|input[_ ]tokens|model[_ ]len)|\#(context)[_ ]limit)\b"#
        let value = #"["']?\s*(?:is|of|:|=)\s*["']?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?![a-z0-9_]|[.,][0-9])"#
        guard let rejection, let range = rejection.range(of: label + value, options: [.regularExpression, .caseInsensitive]),
              let number = Int(rejection[range].filter(\.isNumber)) else { return nil }
        return ModelContextLength(rawValue: number)
    }

    /// The rejection must concern the feature itself, not an encoding, schema or other field.
    private static func rejects(_ feature: String, in rejection: String) -> Bool {
        let subject = #"\b(?:\#(feature))\b"#
        let passive = #"\#(subject) (?:is |are )?(?:not supported|unsupported|not allowed)(?: by this model)?"#
        let active = #"\b(?:unsupported|does not support|doesn't support|invalid role)[: ]+['"]?\#(subject)"#
        let pattern = #"(?:\#(passive)|\#(active))(?=['".,;}]|\s*$)"#
        return rejection.range(of: pattern, options: .regularExpression) != nil
    }

    func run() async throws -> Report {
        let candidates = try routes()
        var metadata = selectedDetails
        var needsList = metadata == nil
        var rejectedAuth: Bool?
        for var route in candidates {
            // Both OpenAI routes use Bearer. During discovery only, try the other
            // authentication scheme on the same origin before declaring the key invalid.
            let usesAPIKey = route.format == .messages
            if rejectedAuth == usesAPIKey { continue }
            var basic: Reply
            do {
                if needsList {
                    metadata = try await list(route)
                    needsList = false
                }
                basic = try await ask(route, .basic)
                if route.format == .chatCompletions, basic.rejection?.contains("max_completion_tokens") == true {
                    route.legacyLimit = true
                    basic = try await ask(route, .basic)
                }
            } catch Failure.authentication {
                if rejectedAuth != nil { throw Failure.authentication }
                rejectedAuth = usesAPIKey
                continue
            }
            guard basic.recognized else { continue }
            var context = metadata?.context
            var caps = metadata?.capabilities ?? [:]
            var mark = CloudModel.Probe.complete
            func check(_ trial: Trial, feature: String, verify: (Reply) -> Bool?) async throws -> Bool? {
                let reply = try await ask(route, trial)
                if let rejection = reply.rejection {
                    context = context ?? Self.contextLimit(rejection)
                    return Self.rejects(feature, in: rejection) ? false : nil
                }
                return reply.recognized && !reply.incomplete ? verify(reply) : nil
            }
            if route.format == .messages {
                caps[.auditory] = false
                caps[.developerRole] = false
                if let thinking = metadata?.messagesThinking {
                    mark = thinking
                    caps[.preservedThinking] = thinking != .noThinking
                } else {
                    let adaptive = try await ask(route, .adaptive)
                    if adaptive.recognized { mark = .adaptive }
                    if adaptive.reasoning != nil || basic.reasoning != nil { caps[.preservedThinking] = true }
                }
            } else {
                if caps[.developerRole] == nil { caps[.developerRole] = try await check(.developer, feature: "developer(?: role)?|role: developer") { _ in true } }
                if caps[.preservedThinking] == nil, route.format == .chatCompletions {
                    let proof = basic.reasoning?.isEmpty == false
                    caps[.preservedThinking] = try await check(.thinking(Self.ping), feature: "reasoning_content") { _ in proof ? true : nil }
                }
            }
            if caps[.tool] == nil {
                caps[.tool] = try await check(.tool, feature: "tools?|tool use|(?:tool|function) calling|functions?") { $0.called ? true : nil }
            }
            if caps[.visual] == nil, let challenge = picture() {
                caps[.visual] = try await check(.picture(challenge.data), feature: "images?|image input|image_url|vision|visual input") { challenge.matches($0.text) ? true : nil }
            }
            if caps[.auditory] == nil, let challenge = await sound() {
                caps[.auditory] = try await check(.sound(challenge.data), feature: "audio|audio input|input_audio") { challenge.matches($0.text) ? true : nil }
            }
            if case nil = context { context = Self.contextLimit(try await ask(route, .context).rejection) }
            try Task.checkCancellation()
            return Report(format: route.format, endpoint: route.url.absoluteString, context: context, capabilities: caps, mark: mark)
        }
        if rejectedAuth != nil { throw Failure.authentication }
        throw Failure.unknownFormat
    }
}
