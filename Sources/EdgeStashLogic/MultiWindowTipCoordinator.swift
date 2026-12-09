/// AppKit-free state machine for the "this app has several windows stashed"
/// advice. The live `StashMultiWindowTip` owns only presentation; every
/// decision about *whether* to present, hide, or fall silent lives here so the
/// behavior grammar (`docs/contracts/behavior-grammar.md`, effect
/// `multi_window_tip`) can be verified without macOS.
///
/// Declared cardinality: at most one present per launch. The advice is shown
/// once while an app holds two or more collapsed stashes; after that it stays
/// quiet until the next launch (or a permanent mute). Transient hides — a Space
/// change, or the collapsed count dipping below two and returning — must not
/// re-present, because the repeating `syncSessions` tick would otherwise re-fire
/// the banner every few seconds.
public struct MultiWindowTipCoordinator {
    /// How a shown tip ended.
    public enum Dismissal: Equatable {
        case remindLater
        case neverAgain
        case timedOut
    }

    /// What the live layer should do in response to an event.
    public enum Action: Equatable {
        case none
        case present(bundleID: String)
        case hide
        /// Hide and persist the permanent mute preference.
        case hideAndMutePermanently
    }

    private var visibleBundleID: String?
    private var quietUntilRelaunch = false

    public init() {}

    /// Consume the whole-device count snapshot once. Only the app named in a
    /// visible tip can end it by dropping below the threshold. A post-capture
    /// candidate wins ties; a periodic tick uses one stable bundle-id order.
    /// The caller need not enumerate windows once this launch has gone quiet.
    public mutating func onSync(
        collapsedCounts: @autoclosure () -> [String: Int],
        preferredBundleID: String? = nil,
        suppressedPermanently: Bool
    ) -> Action {
        if suppressedPermanently { return hideIfVisible() }
        guard visibleBundleID != nil || !quietUntilRelaunch else { return .none }
        let counts = collapsedCounts()
        if let owner = visibleBundleID {
            return (counts[owner] ?? 0) >= 2 ? .none : hideIfVisible()
        }

        let owner: String?
        if let preferredBundleID, (counts[preferredBundleID] ?? 0) >= 2 {
            owner = preferredBundleID
        } else {
            owner = counts.lazy.filter { $0.value >= 2 }.map { $0.key }.min()
        }
        guard let owner else { return .none }
        visibleBundleID = owner
        quietUntilRelaunch = true
        return .present(bundleID: owner)
    }

    /// The active Space changed. The panel is anchored to the main screen, so it
    /// is hidden, but the launch stays quiet — a Space switch is not a reason to
    /// re-advise.
    public mutating func onSpaceChange() -> Action {
        hideIfVisible()
    }

    /// The user acted on the tip, or its countdown elapsed.
    public mutating func onDismiss(_ dismissal: Dismissal) -> Action {
        visibleBundleID = nil
        switch dismissal {
        case .neverAgain:
            quietUntilRelaunch = true
            return .hideAndMutePermanently
        case .remindLater, .timedOut:
            quietUntilRelaunch = true
            return .hide
        }
    }

    /// The Accessibility engine stopped inside the current app launch. Hide any
    /// live panel, but keep the launch quiet: regaining trust is an engine resume,
    /// not a process relaunch. A real relaunch constructs a new coordinator.
    public mutating func onEngineSuspended() -> Action {
        hideIfVisible()
    }

    private mutating func hideIfVisible() -> Action {
        guard visibleBundleID != nil else { return .none }
        visibleBundleID = nil
        return .hide
    }
}
