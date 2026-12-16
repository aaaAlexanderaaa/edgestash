import EdgeStashLogic
import Foundation

extension KeyedDecodingContainer {
    func optional<T: Decodable>(_ type: T.Type, forKey key: Key, onDamage: () -> Void) -> T? {
        do { return try decodeIfPresent(type, forKey: key) }
        catch { onDamage(); return nil }
    }
}

enum HoverMode: String, Codable {
    case rosterFirst, directExpand
}

struct GlobalStashDefaults: Codable, Equatable {
    var material: StashMaterial = .enamel
    var tint = "adaptive"
    var motion: StashWindowMotion = .nudge
    var sides = "both"
    var hoverMode: HoverMode = .rosterFirst
    var revealDelayMS = 150
    var gateSpanX: CGFloat = 60
    var gateSpanY: CGFloat = 60
    var decoratesSlides = true
    var mergesStrips = true
    var fallbackToMinimizeWhenClamped = true

    private enum CodingKeys: String, CodingKey {
        case material, tint, motion, sides, hoverMode, revealDelayMS, gateSpanX, gateSpanY
        case decoratesSlides, mergesStrips
        // Distinct key from early opt-in alpha builds that persisted `false` by default.
        case fallbackToMinimizeWhenClamped = "minimizeClampedOuterWindows"
    }

    init() {}

    init(from decoder: Decoder) throws {
        try self.init(from: decoder, onDamage: {})
    }

    init(from decoder: Decoder, onDamage: () -> Void) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        material = fields.optional(StashMaterial.self, forKey: .material, onDamage: onDamage) ?? material
        tint = fields.optional(String.self, forKey: .tint, onDamage: onDamage).map(StashTintPreset.restoredToken) ?? tint
        motion = fields.optional(StashWindowMotion.self, forKey: .motion, onDamage: onDamage) ?? motion
        sides = fields.optional(String.self, forKey: .sides, onDamage: onDamage) ?? sides
        hoverMode = fields.optional(HoverMode.self, forKey: .hoverMode, onDamage: onDamage) ?? hoverMode
        revealDelayMS = fields.optional(Int.self, forKey: .revealDelayMS, onDamage: onDamage) ?? revealDelayMS
        gateSpanX = max(0, min(500, fields.optional(CGFloat.self, forKey: .gateSpanX, onDamage: onDamage) ?? gateSpanX))
        gateSpanY = max(0, min(500, fields.optional(CGFloat.self, forKey: .gateSpanY, onDamage: onDamage) ?? gateSpanY))
        decoratesSlides = fields.optional(Bool.self, forKey: .decoratesSlides, onDamage: onDamage) ?? decoratesSlides
        mergesStrips = fields.optional(Bool.self, forKey: .mergesStrips, onDamage: onDamage) ?? mergesStrips
        fallbackToMinimizeWhenClamped = fields.optional(Bool.self, forKey: .fallbackToMinimizeWhenClamped, onDamage: onDamage) ?? fallbackToMinimizeWhenClamped
    }
}

enum RawJSONObject: Codable, Equatable {
    case object([String: RawJSONObject]), array([RawJSONObject]), string(String)
    case bool(Bool), integer(Int64), number(Decimal), null

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let flag = try? value.decode(Bool.self) { self = .bool(flag) }
        else if let integer = try? value.decode(Int64.self) { self = .integer(integer) }
        else if let number = try? value.decode(Decimal.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([RawJSONObject].self) { self = .array(array) }
        else { self = .object(try value.decode([String: RawJSONObject].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

enum PreferenceChangeDomain: Hashable {
    case general, apps, displays, shortcuts, menuBar, labs(String)
}

struct StoredDocumentV4: Codable, Equatable {
    static let currentVersion = 4
    let version = Self.currentVersion
    var captureScope: CaptureScope = .selectedApps
    var excludedBundleIDs: [String] = []
    var globalDefaults = GlobalStashDefaults()
    var apps: [String: AppStashProfile] = [:]
    var enabledLabs: [String: Bool] = [:]
    var labConfigs: [String: RawJSONObject] = [:]
    var expandAllChord: AppChord?
    var transientMods: UInt?
    var transientKey: UInt16?
    var launchAtLogin: Bool?
    var showsMenuBarToggle: Bool?
    var appLanguage: AppLanguage?
    var advisedSeamRevealLimitation: Bool?
    var dockClearance: String?
    var edgeMap: [String: DisplayEdgeSelection]?

    static let recorderID = "labs.diagnostics.perfRecorder"
    var diagnosticsRecorderEnabled: Bool? {
        get { enabledLabs[Self.recorderID] }
        set { enabledLabs[Self.recorderID] = newValue }
    }

    // Load metadata is never encoded.
    private(set) var sourceVersion = Self.currentVersion
    var partiallyDecoded = false

    mutating func markPersisted() {
        sourceVersion = Self.currentVersion
        partiallyDecoded = false
    }

    private enum CodingKeys: String, CodingKey {
        case version, captureScope, excludedBundleIDs, globalDefaults, apps, enabledLabs, labConfigs
        case expandAllChord, transientMods, transientKey, launchAtLogin, showsMenuBarToggle, appLanguage
        case advisedSeamRevealLimitation, dockClearance, edgeMap
    }

    private enum LegacyKeys: String, CodingKey {
        case approachWidth, approachHeight, revealWaitMS, decoratesSlides, mergesStrips, diagnosticsRecorderEnabled
    }

    init() {}

    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        var partial = false
        func read<T: Decodable, K: CodingKey>(_ type: T.Type, _ key: K, in container: KeyedDecodingContainer<K>) -> T? {
            do { return try container.decodeIfPresent(type, forKey: key) }
            catch { partial = true; return nil }
        }
        func field<T: Decodable>(_ key: CodingKeys) -> T? { read(T.self, key, in: values) }
        func entries<T: Decodable>(_ key: CodingKeys, _ type: T.Type,
                                    decode: (Decoder) throws -> T = { try T(from: $0) },
                                    accepting: (T) -> Bool = { _ in true }) -> [String: T] {
            guard values.contains(key) else { return [:] }
            guard let entries = try? values.nestedContainer(keyedBy: EntryKey.self, forKey: key) else {
                partial = true; return [:]
            }
            var result: [String: T] = [:]
            for key in entries.allKeys {
                if let value = try? decode(entries.superDecoder(forKey: key)), accepting(value) {
                    result[key.stringValue] = value
                } else { partial = true }
            }
            return result
        }
        sourceVersion = field(.version) ?? 3
        captureScope = field(.captureScope) ?? .selectedApps
        if values.contains(.excludedBundleIDs) {
            do {
                var list = try values.nestedUnkeyedContainer(forKey: .excludedBundleIDs)
                while !list.isAtEnd {
                    let item = try list.superDecoder()
                    if let id = try? String(from: item) { excludedBundleIDs.append(id) }
                    else { partial = true }
                }
            } catch { partial = true; captureScope = .selectedApps }
        }
        if values.contains(.globalDefaults) {
            do {
                globalDefaults = try GlobalStashDefaults(from: values.superDecoder(forKey: .globalDefaults)) { partial = true }
            } catch { partial = true }
        }
        apps = entries(.apps, AppStashProfile.self, decode: {
            try AppStashProfile(from: $0) { partial = true }
        })
        enabledLabs = entries(.enabledLabs, Bool.self)
        labConfigs = entries(.labConfigs, RawJSONObject.self, accepting: { if case .object = $0 { return true }; return false })
        expandAllChord = field(.expandAllChord)
        transientMods = field(.transientMods)
        transientKey = field(.transientKey)
        launchAtLogin = field(.launchAtLogin)
        showsMenuBarToggle = field(.showsMenuBarToggle)
        appLanguage = field(.appLanguage)
        advisedSeamRevealLimitation = field(.advisedSeamRevealLimitation)
        dockClearance = field(.dockClearance)
        edgeMap = field(.edgeMap)
        if sourceVersion < Self.currentVersion {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            if let width = read(CGFloat.self, .approachWidth, in: legacy), width >= 0 { globalDefaults.gateSpanX = min(500, width) }
            if let height = read(CGFloat.self, .approachHeight, in: legacy), height >= 0 { globalDefaults.gateSpanY = min(500, height) }
            if let delay = read(Int.self, .revealWaitMS, in: legacy) { globalDefaults.revealDelayMS = delay }
            if let decorates = read(Bool.self, .decoratesSlides, in: legacy) { globalDefaults.decoratesSlides = decorates }
            if let merges = read(Bool.self, .mergesStrips, in: legacy) { globalDefaults.mergesStrips = merges }
            if let recorder = read(Bool.self, .diagnosticsRecorderEnabled, in: legacy) {
                diagnosticsRecorderEnabled = recorder
                if recorder { enabledLabs["labs.diagnostics"] = true }
            }
            for (id, var profile) in apps {
                // A missing v3 material or motion meant glass or slide, not inheritance.
                var appearance = profile.appearance ?? StashAppearance()
                if appearance.material == nil { appearance.material = StashMaterial.glass.rawValue }
                if appearance.motion == nil { appearance.motion = StashWindowMotion.slide.rawValue }
                profile.appearance = appearance
                profile.sides = profile.sides ?? "both"
                apps[id] = profile
            }
        }
        partiallyDecoded = partial
    }
}

private struct EntryKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
