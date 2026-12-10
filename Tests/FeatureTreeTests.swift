import EdgeStashLogic

func runFeatureTreeTests(_ expect: (Bool, String) -> Void) {
    func spec(_ id: String, _ parent: String? = nil, requires: [String] = [],
              enabled: Bool = true) -> FeatureSpec {
        FeatureSpec(id: id, parentID: parent, requires: requires, titleKey: id + ".title",
                    summaryKey: id + ".summary", maturity: .lab, defaultEnabled: enabled)
    }
    func error(_ specs: [FeatureSpec]) -> FeatureTreeError? {
        if case .failure(let error) = FeatureTreePolicy.validate(specs: specs) { return error }
        return nil
    }

    expect(error([spec("A"), spec("A")]) == .duplicateID("A"), "duplicate feature IDs are rejected")
    expect(error([spec("A", "B")]) == .missingParent(feature: "A", parent: "B"), "missing feature parent is rejected")
    expect(error([spec("A", requires: ["B"])]) == .missingRequirement(feature: "A", requirement: "B"),
           "missing cross-branch requirement is rejected")
    expect(error([spec("A", "A")]) == .cycle("A") && error([spec("A", requires: ["A"])]) == .cycle("A"),
           "direct cycles in either edge type are rejected")
    let cycle = [spec("A", requires: ["C"]), spec("B", "A"), spec("C", "B")]
    expect(error(cycle) == .cycle("A"), "cycles across parent and requirement edges are rejected")
    expect(FeatureTreePolicy.orderedTree(specs: cycle).isEmpty
        && !FeatureTreePolicy.effectiveEnabled(id: "A", specs: cycle, desired: [:]),
        "malformed catalogs cannot render or activate features")

    let catalog = [spec("A2", "A"), spec("B"), spec("A1a", "A1", requires: ["B1", "B2"]),
                   spec("A1", "A"), spec("B1", "B", enabled: false), spec("A"), spec("B2", "B")]
    expect(error(catalog) == nil, "valid cross-branch graph is accepted")
    let rows = FeatureTreePolicy.orderedTree(specs: catalog)
    expect(rows == FeatureTreePolicy.orderedTree(specs: catalog.reversed())
        && rows.map(\.id) == ["A", "A1", "A1a", "A2", "B", "B1", "B2"]
        && rows.map(\.depth) == [0, 1, 2, 1, 0, 1, 1],
        "tree order is deterministic, depth first and independent of prerequisite edges")

    let desired = ["A1a": true, "B1": true, "unregistered": false]
    func on(_ id: String, _ saved: [String: Bool]) -> Bool {
        FeatureTreePolicy.effectiveEnabled(id: id, specs: catalog, desired: saved)
    }
    func reason(_ id: String, _ saved: [String: Bool]) -> FeatureDisabledReason? {
        FeatureTreePolicy.disabledReason(id: id, specs: catalog, desired: saved)
    }
    let off = FeatureTreePolicy.setDesired(id: "A", enabled: false, desired: desired)
    expect(off == ["A1a": true, "B1": true, "unregistered": false, "A": false],
           "changing a branch writes only that branch's desired bit")
    expect(!on("A1", off) && !on("A1a", off) && reason("A1a", off) == .parentOff("A1"),
           "a disabled root pauses children and grandchildren")
    expect(on("A1a", FeatureTreePolicy.setDesired(id: "A", enabled: true, desired: off)),
           "turning the branch back on restores the checked grandchild")
    expect(!on("A1a", [:]) && reason("A1a", [:]) == .missingPrerequisite(["B1"]),
           "a disabled-by-default cross-branch requirement blocks an otherwise enabled leaf")
    expect(on("A1a", desired) && !on("unknown", desired), "activation requires a known ID and every prerequisite")
    expect(reason("A1a", ["B": false]) == .missingPrerequisite(["B1", "B2"]),
           "all effectively disabled prerequisites are available for the dependency badge")
    expect(reason("A1a", ["A1a": false, "B": false]) == nil,
           "a deliberately switched-off leaf is not shown as paused")
}
