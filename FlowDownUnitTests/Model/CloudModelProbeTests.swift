import Combine
@testable import FlowDown
import Foundation
import Storage
import Testing

@Suite(.serialized, .globalAppState)
@MainActor
struct CloudModelProbeTests {
    typealias Format = CloudModel.ResponseFormat
    typealias Object = [String: Any]

    private func model(_ format: Format = .chatCompletions) -> CloudModel {
        CloudModel(deviceId: "test", model_identifier: "sample", model_list_endpoint: format.defaultModelListEndpoint,
                   endpoint: "https://example.invalid/gateway/v1" + format.pathSuffix, token: "fake", headers: ["X-Gateway": "pass"],
                   bodyFields: #"{"input":"private","max_tokens":999999}"#, capabilities: [.auditory], response_format: format)
    }

    @MainActor
    private final class Server {
        var format: Format
        var requests: [URLRequest] = []
        var silent = false
        var list = #"{"data":[{"id":"sample"}]}"#
        var reject: (Int, Int)?

        init(_ format: Format) { self.format = format }

        func reply(_ request: URLRequest) throws -> (Data, Int) {
            requests.append(request)
            #expect(request.url?.host == "example.invalid" && request.value(forHTTPHeaderField: "X-Gateway") == "pass")
            if let (at, status) = reject, requests.count == at { return (Data(), status) }
            if request.httpMethod == "GET" {
                #expect(request.url?.path == "/gateway/v1/models")
                return (Data(list.utf8), 200)
            }
            guard request.url?.path == "/gateway/v1" + format.pathSuffix else { return (Data(), 404) }
            if format == .messages {
                #expect(request.value(forHTTPHeaderField: "x-api-key") == "fake" && request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
            } else { #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fake") }
            let data = try #require(request.httpBody)
            let input = String(decoding: data, as: UTF8.self)
            #expect(data.count < 1000 && !input.contains("private") && !input.contains("999999"))
            if input.contains(":0") { return (Data(#"{"error":{"message":"maximum context length is 128,000 tokens"}}"#.utf8), 400) }
            if input.contains("developer") { return (Data(#"{"error":{"message":"Unsupported role: developer"}}"#.utf8), 400) }
            let tool = !silent && input.contains("get_code")
            let text = !silent && (input.contains("image") || input.contains("audio")) ? "1234" : "OK"
            let output: Object
            switch format {
            case .chatCompletions:
                var message: Object = ["content": text, "reasoning_content": "thought"]
                if tool { message["tool_calls"] = [["id": "a", "type": "function", "function": ["name": "get_code", "arguments": "{}"]] as Object] }
                output = ["choices": [["message": message]]]
            case .responses:
                let item: Object = tool ? ["type": "function_call", "name": "get_code", "arguments": "{}"] : ["type": "message", "content": [["type": "output_text", "text": text]]]
                output = ["output": [item]]
            case .messages:
                let item: Object = tool ? ["type": "tool_use", "name": "get_code", "input": Object()] : ["type": "text", "text": text]
                output = ["type": "message", "content": [item]]
            }
            return (try JSONSerialization.data(withJSONObject: output), 200)
        }

        func probe(_ model: CloudModel) -> CloudModelProbe {
            var probe = CloudModelProbe(model: model)
            probe.send = reply
            probe.sound = { .init(digits: "1234", data: Data([1])) }
            probe.picture = { .init(digits: "1234", data: Data([2])) }
            return probe
        }
    }

    @Test
    func `media challenges use local PNG and speech buffers and require the exact digits`() async throws {
        let picture = try #require(ProbeMedia.picture())
        #expect(picture.data.starts(with: [137, 80, 78, 71]) && picture.digits.count == 4)
        #expect(picture.matches(picture.digits + "\n") && !picture.matches("OK"))
        if let sound = await ProbeMedia.sound() {
            #expect(sound.data.starts(with: Data("RIFF".utf8)) && sound.data.count > 44 && sound.digits.count == 4)
            print("Probe rendered \(sound.data.count) bytes of local speech")
        } else { print("Probe speech unavailable; auditory remains unknown") }
    }

    @Test(arguments: Format.allCases)
    func `finds the actual route and checks answers rather than HTTP acceptance`(_ format: Format) async throws {
        let input = model()
        let server = Server(format)
        let report = try await server.probe(input).run()
        #expect(report.format == format && report.context?.rawValue == 128_000)
        #expect(report.capabilities[.visual] == true && report.capabilities[.tool] == true)
        #expect(report.capabilities[.auditory] == (format != .messages) && report.capabilities[.developerRole] == false)
        if format == .chatCompletions { #expect(report.capabilities[.preservedThinking] == true) }
        #expect(server.requests.count <= 9)
        report.apply(to: input)
        #expect(input.endpoint.hasSuffix(format.pathSuffix) && input.model_list_endpoint == format.defaultModelListEndpoint && input.isProbed)
        server.silent = true
        let unknown = try await server.probe(input).run()
        #expect(unknown.capabilities[.visual] == nil && unknown.capabilities[.tool] == nil)
        if format != .messages { #expect(unknown.capabilities[.auditory] == nil) }
        unknown.apply(to: input)
        #expect(input.capabilities.contains(.visual) && input.capabilities.contains(.tool))
    }

    @Test
    func `list facts avoid challenges and a native thinking type survives both file paths`() async throws {
        let input = model(.messages)
        let server = Server(.messages)
        server.list = #"{"data":[{"id":"sample","max_input_tokens":131072,"tool_call":true,"capabilities":{"image_input":{"supported":false},"thinking":{"supported":true,"types":{"enabled":{"supported":true},"adaptive":{"supported":false}}}}}]}"#
        let report = try await server.probe(input).run()
        #expect(server.requests.count == 2 && report.capabilities[.visual] == false && report.capabilities[.preservedThinking] == true)
        report.apply(to: input)
        let data = try PropertyListEncoder().encode(input)
        let file = try PropertyListDecoder().decode(CloudModelFile.self, from: data)
        let copy = file.makeCloudModel().clone()
        #expect(copy.probe == .enabled && copy.context.rawValue == 131_072)
        copy.update(\.context, to: .short_4k)
        #expect(copy.isProbed)
        copy.update(\.model_identifier, to: "another")
        #expect(!copy.isProbed)
        let exported = try PropertyListDecoder().decode(CloudModel.self, from: data)
        #expect(exported.isProbed)
        exported.update(\.endpoint, to: "https://other.invalid")
        #expect(!exported.isProbed)
    }

    @Test
    func `unavailable credentials, rate limits, timeouts, redirects and offline abort even after success`() async throws {
        for status in [401, 402, 403, 408, 429, 502, 307] {
            let server = Server(.chatCompletions)
            server.reject = (3, status)
            let input = model()
            await #expect(throws: CloudModelProbe.Failure.self) { try await server.probe(input).run() }
            #expect(server.requests.count == 3 && !input.isProbed)
        }
        let input = model()
        input.update(\.model_list_endpoint, to: "https://other.invalid/models")
        var probe = CloudModelProbe(model: input)
        probe.send = { request in
            #expect(request.url?.host == "example.invalid")
            throw URLError(.notConnectedToInternet)
        }
        await #expect(throws: URLError.self) { try await probe.run() }
        #expect(CloudModelProbe.contextLimit("max_tokens must be at most 8192")?.rawValue == nil)
    }

    @Test
    func `automatic once, manual again, cancellation and late edits`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let probes = manager.probes
        let original = probes.makeProbe
        let server = Server(.chatCompletions)
        probes.makeProbe = server.probe
        let input = model()
        input.update(\.token, to: "")
        let id = manager.newCloudModel(profile: input).id
        var completions = 0
        let subscription = probes.changes.sink { changed, state in
            if changed == id, case .finished = state { completions += 1 }
        }
        defer {
            subscription.cancel()
            probes.makeProbe = original
            manager.removeCloudModel(identifier: id)
        }
        await Task.yield()
        #expect(server.requests.isEmpty)
        manager.editCloudModel(identifier: id, updatesSecrets: true) { $0.update(\.token, to: "fake") }
        try await ConvTest.waitUntil { completions == 1 }
        #expect(manager.cloudModel(identifier: id)?.isProbed == true)
        let count = server.requests.count
        manager.editCloudModel(identifier: id) { $0.update(\.context, to: .short_4k) }
        await manager.waitForPendingCloudModelWrites()
        #expect(server.requests.count == count && manager.cloudModel(identifier: id)?.context == .short_4k)
        probes.start(id)
        try await ConvTest.waitUntil { completions == 2 }
        #expect(manager.cloudModel(identifier: id)?.context.rawValue == 128_000)
        manager.editCloudModel(identifier: id) { $0.update(\.model_identifier, to: "next") }
        await Task.yield()
        #expect(!probes.isRunning(id) && manager.cloudModel(identifier: id)?.isProbed == false)
        probes.start(id)
        probes.cancel(id)
        await Task.yield()
        #expect(manager.cloudModel(identifier: id)?.isProbed == false)
        probes.start(id)
        manager.editCloudModel(identifier: id) { $0.update(\.context, to: .short_8k) }
        try await ConvTest.waitUntil { !probes.isRunning(id) }
        #expect(manager.cloudModel(identifier: id)?.context == .short_8k && manager.cloudModel(identifier: id)?.isProbed == false)
    }

    @Test
    func `reading the saved file back during a probe is not an edit`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let probes = manager.probes
        let original = probes.makeProbe
        let server = Server(.chatCompletions)
        let area = try #require(manager.dataAreaForCloudModels)
        var before: Date?
        var after: Date?
        let input = model()
        let id = manager.newCloudModel(profile: input).id
        probes.makeProbe = { model in
            var probe = server.probe(model)
            probe.send = { request in
                if before == nil {
                    before = manager.cloudModel(identifier: id)?.creation
                    await manager.waitForPendingCloudModelWrites()
                    manager.adoptDataAreaLoad(SmallFileStore.loadAll(CloudModelFile.self, in: area), for: area)
                    after = manager.cloudModel(identifier: id)?.creation
                }
                return try server.reply(request)
            }
            return probe
        }
        var failure: CloudModelProbe.Failure?
        let subscription = probes.changes.sink { changed, state in
            if changed == id, case let .failed(reason) = state { failure = reason }
        }
        defer {
            subscription.cancel()
            probes.makeProbe = original
            manager.removeCloudModel(identifier: id)
        }
        try await ConvTest.waitUntil { probes.results[id] != nil }
        #expect(failure == nil && manager.cloudModel(identifier: id)?.isProbed == true)
        #expect(before != after)
        guard case .finished = probes.results[id] else {
            Issue.record("The result of an automatic probe is not kept")
            return
        }
        probes.cancel(id)
        #expect(probes.results[id] == nil)
    }

    @Test
    func ambiguousRejectionsKeepSettings() async throws {
        #expect(CloudModelProbe.contextLimit("requested context length: 4096 tokens")?.rawValue == nil)
        #expect(CloudModelProbe.contextLimit("max_input_tokens: 32768")?.rawValue == 32_768)
        let input = model()
        input.update(\.capabilities, to: [.visual, .auditory, .tool])
        let server = Server(.chatCompletions)
        var probe = server.probe(input)
        probe.send = { request in
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            if body.contains("image") { return (Data("unsupported image format: PNG; use JPEG".utf8), 400) }
            if body.contains("audio") { return (Data("unsupported audio encoding".utf8), 400) }
            if body.contains("get_code") { return (Data("unknown field in function parameters".utf8), 400) }
            if body.contains(":0") { return (Data("context length exceeded by 128 tokens".utf8), 400) }
            return try server.reply(request)
        }
        let report = try await probe.run()
        #expect(report.context?.rawValue == nil)
        for cap in [ModelCapabilities.visual, .auditory, .tool] { #expect(report.capabilities[cap] == nil) }
        #expect(report.capabilities[.developerRole] == false)
        report.apply(to: input)
        #expect(input.context == .medium_64k)
        #expect(input.capabilities.isSuperset(of: [.visual, .auditory, .tool]))
    }

    @Test(arguments: [true, false])
    func discoversNativeAuthenticationOnGateway(listNeedsKey: Bool) async throws {
        let input = model()
        input.update(\.endpoint, to: "https://example.invalid/gateway/v1")
        let server = Server(.messages)
        server.list = #"{"data":[{"id":"sample","max_input_tokens":200000}]}"#
        var probe = server.probe(input)
        probe.send = { request in
            if !listNeedsKey, request.httpMethod == "GET" { return try server.reply(request) }
            guard request.value(forHTTPHeaderField: "x-api-key") == "fake" else { return (Data(), 401) }
            return try server.reply(request)
        }
        let report = try await probe.run()
        #expect(report.format == .messages && report.context?.rawValue == 200_000)
        #expect(report.endpoint == "https://example.invalid/gateway/v1/messages")
        probe.send = { _ in (Data(), 401) }
        await #expect(throws: CloudModelProbe.Failure.authentication) { try await probe.run() }
    }

    @Test
    func earlyManualAttemptKeepsAutomaticSetup() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let probes = manager.probes
        let original = probes.makeProbe
        let server = Server(.chatCompletions)
        probes.makeProbe = server.probe
        let input = model()
        input.update(\.model_identifier, to: "")
        let id = manager.newCloudModel(profile: input).id
        defer {
            probes.makeProbe = original
            manager.removeCloudModel(identifier: id)
        }
        try await ConvTest.waitUntil { probes.awaitsSetup(id) }
        probes.start(id)
        try #require(probes.awaitsSetup(id))
        manager.editCloudModel(identifier: id) { $0.update(\.model_identifier, to: "sample") }
        try await ConvTest.waitUntil { manager.cloudModel(identifier: id)?.isProbed == true && !probes.isRunning(id) }
        #expect(manager.cloudModel(identifier: id)?.context.rawValue == 128_000)
    }

    @Test
    func externalEditsInvalidateTheSavedProbe() throws {
        let input = model(.messages)
        input.update(\.endpoint, to: "https://example.invalid/gateway/v1/messages?api_key=private-value")
        input.markProbed(.adaptive)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let sanitized = CloudModelSecretSanitizer.sanitize(CloudModelFile(cloudModel: input, stripSecrets: false), isInAppEdit: true)
        let disk = try encoder.encode(sanitized.file)
        #expect(!String(decoding: disk, as: UTF8.self).contains("private-value"))
        let file = try PropertyListDecoder().decode(CloudModelFile.self, from: disk)
        let hydrated = file.makeCloudModel(secret: sanitized.secret)
        #expect(hydrated.endpoint == input.endpoint && hydrated.probe == .adaptive)
        for data in try [encoder.encode(input), disk] {
            let original = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? Object)
            for (key, value) in [("model_identifier", "next"), ("endpoint", "https://example.invalid/other/v1/messages")] {
                var fields = original
                fields[key] = value
                let edited = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
                let imported = try PropertyListDecoder().decode(CloudModel.self, from: edited)
                let restored = try PropertyListDecoder().decode(CloudModelFile.self, from: edited).makeCloudModel()
                #expect(!imported.isProbed && !restored.isProbed)
            }
        }
    }
}
