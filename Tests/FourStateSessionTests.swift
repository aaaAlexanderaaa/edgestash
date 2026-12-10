import EdgeStashLogic

func runFourStateSessionTests(_ expect: (Bool, String) -> Void) {
    typealias State = WindowVisualState
    typealias Action = FourStateSessionPolicy.Action
    let rows: [(State, [Action: State])] = [
        (.idle, [.stash: .stashed]),
        (.stashed, [.peek: .peeking, .pin: .pinned, .release: .idle]),
        (.peeking, [.pin: .pinned, .collapse: .stashed, .release: .idle]),
        (.pinned, [.unpin: .peeking, .collapse: .stashed, .release: .idle])
    ]
    expect(rows.map(\.0) == State.allCases, "the transition matrix covers every visual state")
    for (state, expected) in rows {
        for action in Action.allCases {
            let next = FourStateSessionPolicy.transition(from: state, action: action)
            expect(next == expected[action], "\(state) + \(action) has the declared destination or is refused")
        }
        expect(state.hasEdgeHome == (state != .idle), "only a managed state owns an edge home")
        expect(state.isPinned == (state == .pinned), "pin ownership matches the committed visual state")
        expect(state.allowsAutomaticCollapse == (state == .peeking), "only a peek may collapse automatically")
        guard state.hasEdgeHome else { continue }
        let released = FourStateSessionPolicy.transition(from: state, action: .release)
        expect(released?.hasEdgeHome == false &&
               released.flatMap { FourStateSessionPolicy.sessionAlias("Sample", in: $0) } == nil,
               "releasing from \(state) severs edge membership and alias")
    }

    let pinned = FourStateSessionPolicy.transition(from: .peeking, action: .pin)
    expect(pinned?.hasEdgeHome == true &&
           pinned.flatMap { FourStateSessionPolicy.sessionAlias("  Sample\n", in: $0) } == "Sample",
           "pin retains edge membership and the trimmed live alias")
    expect(FourStateSessionPolicy.sessionAlias(" \n ", in: .peeking) == nil &&
           FourStateSessionPolicy.sessionAlias(nil, in: .stashed) == nil,
           "empty or absent aliases clear the live label")
}
