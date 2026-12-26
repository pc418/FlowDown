@testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct ModelContextLengthTests {
    @Test
    func `the stored form is one integer and presets keep their titles`() throws {
        for (length, number) in [(ModelContextLength.long_200k, 200_000), (try #require(.init(rawValue: 131_072)), 131_072)] {
            #expect(try JSONEncoder().encode([length]) == Data("[\(number)]".utf8))
            #expect(try JSONDecoder().decode([ModelContextLength].self, from: Data("[\(number)]".utf8)) == [length])
        }
        #expect(ModelContextLength.allCases.map(\.rawValue) == [4000, 8000, 16000, 32000, 64000, 100_000, 200_000, 1_000_000, 2_147_483_647])
        #expect(ModelContextLength.long_200k.title == String(localized: "Long") + " 200k")
        #expect(ModelContextLength(rawValue: 131_072)?.title == 131_072.formatted())
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([ModelContextLength].self, from: Data("[0]".utf8)) }
    }

    @Test
    func `typed input accepts only positive whole numbers`() {
        #expect(ModelContextLength(input: " 131072\n")?.rawValue == 131_072)
        #expect(ModelContextLength(input: "8000") == .short_8k)
        for input in ["", "0", "-5", "1.5", "128k", "99999999999999999999"] { #expect(ModelContextLength(input: input)?.rawValue == nil) }
    }

    @Test
    @MainActor
    func `a cloud model keeps a number that is not a preset through saving, reloading, export and import`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let length = try #require(ModelContextLength(rawValue: 131_072))
        let model = CloudModel(deviceId: Storage.deviceId, model_identifier: "custom-context", endpoint: "https://example.invalid/v1/chat/completions")
        let other = CloudModel(deviceId: Storage.deviceId, model_identifier: "preset-context", endpoint: model.endpoint, context: .long_200k)
        manager.insertCloudModel(model)
        manager.insertCloudModel(other)
        defer { [model, other].forEach { manager.removeCloudModel(identifier: $0.id) } }

        manager.editCloudModel(identifier: model.id) { $0.update(\.context, to: length) }
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        #expect(manager.modelContextLength(identifier: model.id) == 131_072)

        // The files as another device gets them, beside one with a damaged extension field.
        let area = try #require(manager.dataAreaForCloudModels)
        let text = try String(contentsOf: SmallFileKind.model.fileURL(in: area, id: model.id), encoding: .utf8)
        #expect(text.contains("<integer>131072</integer>"))
        let oldID = UUID().uuidString
        let oldURL = SmallFileKind.model.fileURL(in: area, id: oldID)
        var old = try #require(PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any])
        old["objectId"] = oldID
        old["context"] = old.removeValue(forKey: "exactContext")
        try PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0).write(to: oldURL)
        defer { try? FileManager.default.removeItem(at: oldURL) }
        let damagedID = UUID().uuidString
        let invalid = SmallFileKind.model.fileURL(in: area, id: damagedID)
        try Data(text.replacingOccurrences(of: model.id, with: damagedID).replacingOccurrences(of: "<integer>131072</integer>", with: "<integer>0</integer>").utf8).write(to: invalid)
        defer { try? FileManager.default.removeItem(at: invalid) }
        let loaded = SmallFileStore.loadAll(CloudModelFile.self, in: area)
        #expect(loaded.items.first { $0.objectId == model.id }?.context == length && loaded.items.first { $0.objectId == other.id }?.context == .long_200k)
        #expect(loaded.items.first { $0.objectId == oldID }?.context == length)
        let rewritten = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: oldURL), format: nil) as? [String: Any])
        #expect(rewritten["context"] as? Int == 100_000 && rewritten["exactContext"] as? Int == 131_072)
        #expect(loaded.unreadableFiles.isEmpty && loaded.items.first { $0.objectId == damagedID }?.context == .long_100k)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(ModelManager.flowdownModelConfigurationExtension)")
        defer { try? FileManager.default.removeItem(at: file) }
        try PropertyListEncoder().encode(#require(manager.cloudModel(identifier: model.id))).write(to: file)
        let imported = try manager.importCloudModel(at: file)
        defer { manager.removeCloudModel(identifier: imported.id) }
        #expect(imported.context == length)
    }

    @Test
    func `a local model keeps a number that is not a preset`() throws {
        var model = LocalModel(model_identifier: "scope/model", downloaded: Date(timeIntervalSince1970: 1_800_000_000), size: 1, capabilities: [])
        model.context = try #require(.init(rawValue: 40960))
        #expect(try PropertyListDecoder().decode(LocalModel.self, from: PropertyListEncoder().encode(model)) == model)
    }

    @Test
    func `the legacy database reader keeps every positive number`() throws {
        let directory = try StorageUnitTestSupport.makeTempDir("ContextLength")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = CloudModel(deviceId: "device", model_identifier: "custom-context", context: try #require(.init(rawValue: 131_072)))
        let seeder = try SQLiteTestSeeder(databaseDir: directory)
        try seeder.insert(model)
        seeder.close()
        #expect(LegacySQLiteReader(databaseDir: directory).cloudModel(with: model.id)?.context.rawValue == 131_072)
    }
}
