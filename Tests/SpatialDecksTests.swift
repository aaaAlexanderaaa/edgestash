import EdgeStashLogic
import Foundation

func runSpatialDecksTests(_ expect: (Bool, String) -> Void) {
    typealias P = SpatialDecksPolicy
    func window(_ id: String, _ bundle: String, _ state: WindowVisualState, _ controllable: Bool = true) -> P.Window {
        P.Window(id: id, bundleID: bundle, state: state, isControllable: controllable)
    }
    let deck = P.Deck(id: "work", name: "Work", bundleIDs: ["editor"], sessionIDs: ["specific", "gone"],
                      preferredScreenSetKey: "dock")
    let members = [window("a", "editor", .stashed), window("b", "editor", .pinned),
                   window("specific", "browser", .peeking), window("sibling", "browser", .stashed),
                   window("desktop", "editor", .idle), window("busy", "editor", .stashed, false)]
    expect(P.batch(for: deck, windows: members + [members[0]]) == .pin(["a", "specific"]),
           "a mixed deck pins its available closed and peeking members once, not unrelated siblings")
    expect(P.batch(for: deck, windows: Array(members.dropFirst())) == .collapse(["b", "specific"]),
           "an open deck stashes its controllable edge members together")
    expect(P.batch(for: deck, windows: [window("replacement", "browser", .peeking)]) == nil,
           "a dead specific session never expands its scope to a replacement window")
    expect(P.batch(for: deck, windows: []) == nil, "an empty or fully unavailable deck has no batch")
    let decoded = try? JSONDecoder().decode(P.Deck.self, from: JSONEncoder().encode(deck))
    expect(decoded == deck, "deck identity, explicit membership and topology round-trip locally")

    let missing = P.Deck(id: "empty", name: "Empty", sessionIDs: ["gone"], preferredScreenSetKey: "dock")
    let unbound = P.Deck(id: "plain", name: "Plain", bundleIDs: ["editor"])
    var prompts = P.Suggestions(currentKey: nil)
    expect(prompts.observe(settledKey: "dock", decks: [deck], windows: members) == nil,
           "initial enumeration establishes a baseline, not a hotplug suggestion")
    expect(prompts.observe(settledKey: "laptop", decks: [unbound, deck], windows: members) == nil,
           "saving a deck without an explicit topology never opts it into suggestions")
    expect(prompts.observe(settledKey: "dock", decks: [missing, deck], windows: members) == deck.id,
           "a newly matched topology offers the first actionable deck only")
    expect(prompts.observe(settledKey: "dock", decks: [deck], windows: members) == nil,
           "dismissal, timeout or repeated settled notifications cannot reoffer the same transition")
    _ = prompts.observe(settledKey: "laptop", decks: [deck], windows: members)
    expect(prompts.observe(settledKey: "dock", decks: [deck], windows: []) == nil,
           "a matching topology with no live members is inert")
    _ = prompts.observe(settledKey: "laptop", decks: [deck], windows: members)
    expect(prompts.observe(settledKey: "dock", decks: [deck], windows: members) == deck.id,
           "a genuine later return to the same topology may offer again")
}
