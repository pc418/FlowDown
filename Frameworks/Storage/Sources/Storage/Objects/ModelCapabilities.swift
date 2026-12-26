import Foundation

public enum ModelCapabilities: String, Codable, CaseIterable, Equatable, Sendable {
    case visual, auditory, tool, developerRole
    /// Thinking models whose prior reasoning must be sent back as `reasoning_content`.
    case preservedThinking
}

/// Any positive number of tokens, stored as that integer. `allCases` are the presets.
public struct ModelContextLength: RawRepresentable, Codable, CaseIterable, Hashable, Sendable {
    public let rawValue: Int

    public init?(rawValue: Int) {
        guard rawValue > 0 else { return nil }
        self.rawValue = rawValue
    }

    /// Older versions decode an enum, so keep an understood value in `context`.
    var compatiblePreset: Self { Self.allCases.last { $0.rawValue <= rawValue } ?? .short_4k }

    private init(preset: Int) { rawValue = preset }

    public static let short_4k = Self(preset: 4000)
    public static let short_8k = Self(preset: 8000)
    public static let medium_16k = Self(preset: 16000)
    public static let medium_32k = Self(preset: 32000)
    public static let medium_64k = Self(preset: 64000)
    public static let long_100k = Self(preset: 100_000)
    public static let long_200k = Self(preset: 200_000)
    public static let huge_1m = Self(preset: 1_000_000)
    public static let infinity = Self(preset: 2_147_483_647)

    public static let allCases: [Self] = [.short_4k, .short_8k, .medium_16k, .medium_32k, .medium_64k, .long_100k, .long_200k, .huge_1m, .infinity]
}

public enum ModelTemperaturePreference: String, CaseIterable, Equatable, Codable, Sendable {
    case inherit
    case custom

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .inherit
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
