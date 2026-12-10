import EdgeStashLogic

func runQuickRecallTests(_ expect: (Bool, String) -> Void) {
    typealias Policy = QuickRecallPolicy
    func candidate(_ id: String, _ app: String, _ rank: Int, _ edge: DisplayEdge?,
                   alias: String? = nil, title: String? = nil, document: String? = nil) -> Policy.Candidate {
        .init(window: .init(sessionID: id, appName: app, windowTitle: title,
                            documentName: document, sessionAlias: alias), displayOrder: rank, edge: edge)
    }
    let windows = [
        candidate("alias", "Terminal", 1, .right, alias: "production"),
        candidate("app", "Productivity", 0, .right),
        candidate("title", "Editor", 0, .left, title: "Notes on production"),
        candidate("doc", "Viewer", 0, .right, document: "my-production-plan"),
        candidate("fuzzy", "Preview", 0, .left, title: "Paper road"),
        candidate("split", "Pro", 0, .left, title: "Draft")
    ]
    let ranked = Policy.rankedIDs(windows, query: " PROd ", recentID: "fuzzy")
    expect(ranked == ["alias", "app", "title", "doc", "fuzzy"],
           "alias prefix, app prefix, title/document substring, then single-field subsequence")
    expect(Policy.rankedIDs(windows.reversed(), query: "prod") == ranked, "equal scores have deterministic visual order")
    expect(Policy.rankedIDs(windows, query: "pctv") == ["app"], "ordered characters match an app name")
    expect(Policy.rankedIDs(windows, query: "pdf") == [], "query characters cannot be collected across multiple fields")
    expect(Policy.rankedIDs([candidate("accent", "Cafe", 0, nil, alias: "Résumé")], query: "resume") == ["accent"],
           "case and diacritic differences do not hide a live alias")
    expect(Policy.rankedIDs(windows, query: " ", recentID: "alias") == ["alias", "title", "fuzzy", "split", "app", "doc"],
           "the last interaction precedes display and edge groups without a duplicate")
    expect(Policy.rankedIDs(windows, query: "", recentID: "ended") == ["title", "fuzzy", "split", "app", "doc", "alias"],
           "an ended recent session never reappears")
    expect(Policy.selectedIndex(4, count: 5, queryChanged: true) == 0, "a new query selects its first result")
    expect(Policy.selectedIndex(4, count: 2) == 1, "removing sessions clamps the old selection to a visible row")
    expect(Policy.selectedIndex(2, count: 0) == nil && Policy.selectedIndex(nil, count: 1) == 0,
           "empty and newly populated lists have valid selections")
    expect(Policy.moveSelection(from: 1, delta: 1, count: 4) == 2 &&
           Policy.moveSelection(from: 1, delta: -1, count: 4) == 0, "keyboard navigation moves one row")
    expect(Policy.moveSelection(from: 2, delta: Int.max, count: 3) == 2 &&
           Policy.moveSelection(from: 1, delta: Int.min, count: 3) == 0, "keyboard movement stays within the list")
    expect(Policy.moveSelection(from: nil, delta: 1, count: 0) == nil, "navigation in an empty search is a no-op")
    expect((1...9).compactMap { Policy.directSelectIndex(forDigit: $0, count: 40) } == Array(0...8),
           "the nine direct keys address the first nine visible matches")
    expect([0, -1, 10, 3].allSatisfy { Policy.directSelectIndex(forDigit: $0, count: 2) == nil } &&
           Policy.directSelectIndex(forDigit: 1, count: 0) == nil, "out-of-range keys never index missing rows")
}
