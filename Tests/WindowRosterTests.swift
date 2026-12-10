import Foundation
import EdgeStashLogic

func runWindowRosterTests(_ expect: (Bool, String) -> Void) {
    typealias Window = WindowRosterPolicy.Window
    func terminal(_ id: String, alias: String? = nil, document: String? = nil) -> Window {
        Window(sessionID: id, appName: "Terminal", windowTitle: " zsh ", documentName: document, sessionAlias: alias)
    }
    let entries = [terminal("c"), terminal("a"), terminal("b")]
    let rows = WindowRosterPolicy.rows(entries)
    expect(rows.map(\.sessionID) == ["a", "b", "c"], "roster order follows stable session identity within each app")
    expect(rows.map(\.ordinalLabel) == ["#1", "#2", "#3"], "identical unaliased windows get deterministic ordinals")
    expect(rows == WindowRosterPolicy.rows(entries.reversed()), "input order cannot shuffle duplicate labels")
    let aliases = WindowRosterPolicy.rows([terminal("b", alias: " prod "), terminal("a"), terminal("c", alias: " \n ")])
    expect(aliases[1].primaryTitle == "prod" && aliases[1].subtitle == "Terminal" && aliases[1].ordinalLabel == nil,
           "a trimmed alias replaces the title without an ordinal")
    expect(aliases[0].ordinalLabel == "#1" && aliases[2].ordinalLabel == "#2" && aliases[2].primaryTitle == "zsh",
           "clearing an alias rejoins only the duplicate title group")
    let documents = WindowRosterPolicy.rows([
        terminal("a", document: "file:///synthetic/local/plan%20draft.md"),
        terminal("b", document: "/synthetic/private/zsh"),
        terminal("c", document: "file:///synthetic/%2Ffolder%2Fplan.md")
    ])
    expect(documents[0].subtitle == "plan draft.md · Terminal", "document URLs expose only their decoded basename")
    expect(documents[1].subtitle == "Terminal", "the document repeating the main title is omitted")
    expect(documents[2].subtitle == "plan.md · Terminal", "encoded separators cannot expose document paths")
    let statuses = WindowRosterPolicy.rows([
        Window(sessionID: "a", appName: "Editor", windowTitle: " ", isPinned: true, isSeam: true, isOneOff: true),
        Window(sessionID: "b", appName: "Editor", isSeam: true, isOneOff: true),
        Window(sessionID: "c", appName: "Editor", isOneOff: true)
    ])
    expect(statuses[0].primaryTitle == "Editor" && statuses[0].subtitle.isEmpty, "app name is the fallback, not a repeated subtitle")
    expect(statuses.map(\.badge) == [.pinned, .seam, .oneOff] && rows[0].badge == nil, "one compact status badge has stable precedence")

    let visible = CGRect(x: -800, y: 50, width: 800, height: 600)
    let rail = CGRect(x: -5, y: 620, width: 5, height: 40)
    let card = WindowRosterPolicy.cardFrame(rail: rail, edge: .right, visibleFrame: visible, height: 160)
    expect(card.width == 256 && card.maxX == rail.minX - 10 && card.maxY == visible.maxY,
           "a right-edge roster stays inward on its owning negative-origin display, below the menu bar")
    let low = CGRect(x: -800, y: 40, width: 5, height: 40)
    let left = WindowRosterPolicy.cardFrame(rail: low, edge: .left, visibleFrame: visible, height: 150, width: 220)
    expect(left.width == 240 && left.minX == low.maxX + 10 && left.minY == visible.minY, "left/bottom placement clears the Dock")
    let tall = WindowRosterPolicy.cardFrame(rail: rail, edge: .right, visibleFrame: visible, height: 900, width: 300)
    expect(tall.width == 280 && visible.contains(tall), "oversized rosters stay in the visible display")
    let narrow = CGRect(x: 10, y: -200, width: 200, height: 180)
    expect(WindowRosterPolicy.cardFrame(rail: low, edge: .left, visibleFrame: narrow, height: 400) == narrow,
           "screen containment takes precedence when the visible surface cannot fit a nominal card")
    expect(WindowRosterPolicy.contains(pointer: CGPoint(x: -10, y: 630), rail: rail, card: card),
           "the gap to a right-edge roster belongs to its interaction region")
    expect(WindowRosterPolicy.contains(pointer: CGPoint(x: -790, y: 60), rail: low, card: left),
           "the left-edge bridge works in the opposite direction")
    expect(!WindowRosterPolicy.contains(pointer: CGPoint(x: -10, y: 600), rail: rail, card: card),
           "leaving the bridge vertically allows dismissal")
    expect(!WindowRosterPolicy.contains(pointer: CGPoint(x: -125, y: 630), rail: rail, card: card.offsetBy(dx: -200, dy: 0)),
           "distant surfaces do not create an invisible oversized bridge")
    expect(WindowRosterPolicy.hoverDwell == 0.10 && WindowRosterPolicy.dismissalGrace == 0.18,
           "hover opens after 100ms and dismisses after 180ms outside the rail, bridge and card")
}
