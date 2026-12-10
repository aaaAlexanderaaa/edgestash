public enum FeatureMaturity: String, Codable, Hashable {
    case core, lab
}

public struct FeatureSpec: Identifiable, Hashable {
    public let id: String
    public let parentID: String?
    public let requires: [String]
    public let titleKey: String
    public let summaryKey: String
    public let maturity: FeatureMaturity
    public let defaultEnabled: Bool

    public init(id: String, parentID: String? = nil, requires: [String] = [],
                titleKey: String, summaryKey: String, maturity: FeatureMaturity,
                defaultEnabled: Bool) {
        self.id = id
        self.parentID = parentID
        self.requires = requires
        self.titleKey = titleKey
        self.summaryKey = summaryKey
        self.maturity = maturity
        self.defaultEnabled = defaultEnabled
    }
}

public enum FeatureTreeError: Error, Equatable {
    case duplicateID(String)
    case missingParent(feature: String, parent: String)
    case missingRequirement(feature: String, requirement: String)
    case cycle(String)
}

public enum FeatureDisabledReason: Equatable {
    case parentOff(String)
    case missingPrerequisite([String])
}

public struct FeatureNodeState: Equatable {
    public let desiredEnabled: Bool
    public let effectiveEnabled: Bool
    public let disabledReason: FeatureDisabledReason?
}

public struct FeatureTreeRow: Identifiable, Equatable {
    public let spec: FeatureSpec
    public let depth: Int
    public var id: String { spec.id }
}

public enum FeatureTreePolicy {
    public static func validate(specs: [FeatureSpec]) -> Result<Void, FeatureTreeError> {
        dependencyOrder(specs).map { _ in () }
    }

    public static func dependencyOrder(_ specs: [FeatureSpec]) -> Result<[FeatureSpec], FeatureTreeError> {
        var byID: [String: FeatureSpec] = [:]
        for spec in specs {
            guard byID.updateValue(spec, forKey: spec.id) == nil else {
                return .failure(.duplicateID(spec.id))
            }
        }
        var visiting = Set<String>()
        var visited = Set<String>()
        var order: [FeatureSpec] = []
        func visit(_ spec: FeatureSpec) -> FeatureTreeError? {
            if visited.contains(spec.id) { return nil }
            guard visiting.insert(spec.id).inserted else { return .cycle(spec.id) }
            if let id = spec.parentID {
                guard let parent = byID[id] else { return .missingParent(feature: spec.id, parent: id) }
                if let error = visit(parent) { return error }
            }
            for id in spec.requires {
                guard let required = byID[id] else { return .missingRequirement(feature: spec.id, requirement: id) }
                if let error = visit(required) { return error }
            }
            visiting.remove(spec.id)
            visited.insert(spec.id)
            order.append(spec)
            return nil
        }
        for spec in specs {
            if let error = visit(spec) { return .failure(error) }
        }
        return .success(order)
    }

    public static func orderedTree(specs: [FeatureSpec]) -> [FeatureTreeRow] {
        guard case .success = validate(specs: specs) else { return [] }
        let children = Dictionary(grouping: specs.sorted { $0.id < $1.id }, by: \.parentID)
        var rows: [FeatureTreeRow] = []
        func appendChildren(of parent: String?, depth: Int) {
            for spec in children[parent] ?? [] {
                rows.append(FeatureTreeRow(spec: spec, depth: depth))
                appendChildren(of: spec.id, depth: depth + 1)
            }
        }
        appendChildren(of: nil, depth: 0)
        return rows
    }

    public static func states(specs: [FeatureSpec], desired: [String: Bool]) -> [String: FeatureNodeState] {
        guard case .success(let order) = dependencyOrder(specs) else { return [:] }
        var states: [String: FeatureNodeState] = [:]
        for spec in order {
            let wants = desired[spec.id] ?? spec.defaultEnabled
            var reason: FeatureDisabledReason?
            if wants {
                if let parent = spec.parentID, states[parent]?.effectiveEnabled != true {
                    reason = .parentOff(parent)
                } else {
                    let missing = spec.requires.filter { states[$0]?.effectiveEnabled != true }
                    if !missing.isEmpty { reason = .missingPrerequisite(missing) }
                }
            }
            states[spec.id] = FeatureNodeState(desiredEnabled: wants, effectiveEnabled: wants && reason == nil,
                                               disabledReason: reason)
        }
        return states
    }

    public static func effectiveEnabled(id: String, specs: [FeatureSpec], desired: [String: Bool]) -> Bool {
        states(specs: specs, desired: desired)[id]?.effectiveEnabled == true
    }

    public static func disabledReason(id: String, specs: [FeatureSpec], desired: [String: Bool]) -> FeatureDisabledReason? {
        states(specs: specs, desired: desired)[id]?.disabledReason
    }

    public static func setDesired(id: String, enabled: Bool, desired: [String: Bool]) -> [String: Bool] {
        var updated = desired
        updated[id] = enabled
        return updated
    }
}
