import Foundation

public enum SeamSpaceAvailability: Equatable {
    /// The owning display currently shows an ordinary user Space. The id is
    /// the reveal destination resolved at the moment of interaction.
    case ready(spaceID: UInt64)
    /// Native full-screen and split-full-screen Spaces stay visible in the UI
    /// but are intentionally not migration destinations.
    case disabledFullScreen
    /// The version/runtime query contract is absent or returned an unknown
    /// state. Shared-seam behavior must fail closed.
    case unavailable
}

public enum SeamRevealCommitResult: Equatable { case succeeded, keptMinimized, releaseRequired }

public struct SeamRecoveryPreparation {
    public enum State: Equatable { case idle, pending, prepared(UInt64), refused(SeamSpaceAvailability) }
    public private(set) var state = State.idle
    public private(set) var target: ScreenSetPlacement?
    private var generation: UInt = 0
    public init() {}
    public mutating func select(_ target: ScreenSetPlacement) {
        if self.target != target { cancel(); self.target = target }
    }
    public mutating func begin(_ target: ScreenSetPlacement) -> UInt {
        select(target)
        generation &+= 1
        state = .pending
        return generation
    }
    @discardableResult
    public mutating func complete(_ ticket: UInt, target: ScreenSetPlacement, result: State) -> Bool {
        guard generation == ticket, self.target == target, state == .pending else { return false }
        state = result
        return true
    }
    public mutating func cancel() { generation &+= 1; state = .idle; target = nil }
}

/// Shared by named reveals and wake repair. A failed or uncertain write may
/// already have taken effect, so every post-deminimize failure compensates.
public enum SeamRevealCommit {
    public enum Failure: String {
        case destinationBeforeReveal, opacity, deminimize, destinationAfterDeminimize
        case frame, destinationAfterPlacement, compensation
    }

    public enum AsyncStartResult: Equatable {
        case succeeded, waitingDeminimize, keptMinimized, releaseRequired
    }

    public static func perform(
        confirmsDestination: () -> Bool, restoreOpacity: () -> Bool,
        deminimize: () -> Bool, placeFrame: () -> Bool, reminimize: () -> Bool,
        onFailure: (Failure) -> Void = { _ in }
    ) -> SeamRevealCommitResult {
        func checked(_ operation: () -> Bool, _ failure: Failure) -> Bool {
            let succeeded = operation()
            if !succeeded { onFailure(failure) }
            return succeeded
        }
        guard checked(confirmsDestination, .destinationBeforeReveal),
              checked(restoreOpacity, .opacity) else { return .keptMinimized }
        guard checked(deminimize, .deminimize) else {
            return checked(reminimize, .compensation) ? .keptMinimized : .releaseRequired
        }
        return finishAfterDeminimize(
            confirmsDestination: confirmsDestination,
            placeFrame: placeFrame,
            reminimize: reminimize,
            onFailure: onFailure
        )
    }

    /// Two-phase commit for apps whose AXMinimized write settles asynchronously
    /// (for example Stickies taking ~0.6s). Synchronous apps complete in one
    /// pass with the same three Space checks as `perform`.
    public static func begin(
        confirmsDestination: () -> Bool,
        restoreOpacity: () -> Bool,
        deminimize: () -> Bool,
        isDeminimized: () -> Bool,
        placeFrame: () -> Bool,
        reminimize: () -> Bool,
        onFailure: (Failure) -> Void = { _ in }
    ) -> AsyncStartResult {
        func checked(_ operation: () -> Bool, _ failure: Failure) -> Bool {
            let succeeded = operation()
            if !succeeded { onFailure(failure) }
            return succeeded
        }
        guard checked(confirmsDestination, .destinationBeforeReveal),
              checked(restoreOpacity, .opacity) else { return .keptMinimized }
        guard checked(deminimize, .deminimize) else {
            return checked(reminimize, .compensation) ? .keptMinimized : .releaseRequired
        }
        guard isDeminimized() else {
            return .waitingDeminimize
        }
        switch finishAfterDeminimize(
            confirmsDestination: confirmsDestination,
            placeFrame: placeFrame,
            reminimize: reminimize,
            onFailure: onFailure
        ) {
        case .succeeded: return .succeeded
        case .keptMinimized: return .keptMinimized
        case .releaseRequired: return .releaseRequired
        }
    }

    public static func finishAfterDeminimize(
        confirmsDestination: () -> Bool,
        placeFrame: () -> Bool,
        reminimize: () -> Bool,
        onFailure: (Failure) -> Void = { _ in }
    ) -> SeamRevealCommitResult {
        func checked(_ operation: () -> Bool, _ failure: Failure) -> Bool {
            let succeeded = operation()
            if !succeeded { onFailure(failure) }
            return succeeded
        }
        guard checked(confirmsDestination, .destinationAfterDeminimize),
              checked(placeFrame, .frame),
              checked(confirmsDestination, .destinationAfterPlacement) else {
            return checked(reminimize, .compensation) ? .keptMinimized : .releaseRequired
        }
        return .succeeded
    }
}

/// Share display observations only within one synchronous reconciliation pass.
/// Create a new batch on every poll; reveal preparation and commit checks must
/// read the transport directly so they cannot reuse an earlier observation.
public struct SeamSpaceObservationBatch {
    private var observations: [UInt32: SeamSpaceAvailability] = [:]

    public init() {}

    public mutating func availability(
        for displayID: UInt32,
        read: () -> SeamSpaceAvailability
    ) -> SeamSpaceAvailability {
        if let observed = observations[displayID] { return observed }
        let observed = read()
        observations[displayID] = observed
        return observed
    }
}

public enum SeamRevealPreparation: Equatable {
    /// The window already belongs to the owning display's current Space.
    case reveal
    /// Keep the window minimized, migrate, confirm membership, then reveal.
    case migrate(to: UInt64)
    /// No deminimize or activation is permitted.
    case refuse
}

public enum PendingSeamRevealCancellationAction: Equatable {
    /// There is no reveal transaction for the Space change to cancel.
    case none
    /// Invalidate the transaction and remove its busy gate. The window is
    /// either still minimized or the expansion has already committed.
    case clearTransaction
    /// The collapsed window was deminiaturized, but its expand commit has not
    /// landed. Restore the owned minimize before removing the busy gate.
    case restoreCollapsedMinimizeThenClear
}

/// Space switches animate through transitional window geometry, so markers
/// are dismissed immediately and rebuilt only after the system settles.
/// The 0.7s delay matches the reference product's proven value.
public enum SpaceChangePolicy {
    public static let rebuildDelay: TimeInterval = 0.7

    /// A minimized seam window still belongs to a Space, but its beacon is a
    /// display-anchored signal and therefore remains present on every Space.
    /// Its enabled/disabled interaction state is decided separately by
    /// `seamAvailability`. A slide-stashed window remains Space-anchored and
    /// shows its marker only beside the parked window.
    /// Slide markers sit on transitional window geometry and must hide during
    /// the Space animation. A collapsed seam beacon is display-anchored: hiding
    /// it for `rebuildDelay` is the "appeared once then gone" defect, including
    /// when minimize itself posts a Space change.
    public static func shouldHideMarkerDuringSpaceTransition(
        presentation: StashCollapsePresentation?,
        isCollapsed: Bool
    ) -> Bool {
        if presentation == .systemMinimize, isCollapsed {
            return false
        }
        return true
    }

    public static func shouldShowMarker(
        presentation: StashCollapsePresentation?,
        windowOnActiveSpace: Bool,
        isCollapsed: Bool = true
    ) -> Bool {
        switch presentation {
        case .systemMinimize:
            return isCollapsed || windowOnActiveSpace
        case .slideOffscreen:
            return windowOnActiveSpace
        case nil:
            return true
        }
    }

    /// SkyLight reports ordinary user Spaces as type 0 and native full-screen
    /// / split-full-screen Spaces as type 4 on the supported runtime. Unknown
    /// types fail closed rather than being guessed safe.
    public static func seamAvailability(
        transportAvailable: Bool,
        currentSpaceID: UInt64?,
        currentSpaceType: Int32?
    ) -> SeamSpaceAvailability {
        guard transportAvailable,
              let currentSpaceID,
              currentSpaceID != 0,
              let currentSpaceType else {
            return .unavailable
        }
        switch currentSpaceType {
        case 0:
            return .ready(spaceID: currentSpaceID)
        case 4:
            return .disabledFullScreen
        default:
            return .unavailable
        }
    }

    /// A blocked seam reveal is explained once per machine. Repeating the
    /// same panel on every click or failed hover is noise; the disabled
    /// beacon remains the standing signal.
    public static func shouldPresentSeamLimitationExplanation(alreadyAdvised: Bool) -> Bool {
        !alreadyAdvised
    }

    public static func shouldBeginSeamDwell(availability: SeamSpaceAvailability) -> Bool {
        if case .ready = availability { return true }
        return false
    }

    /// Membership must be readable before any reveal. A known same-Space
    /// window can reveal immediately; a known different-Space window must
    /// migrate and be confirmed first.
    public static func seamRevealPreparation(
        availability: SeamSpaceAvailability,
        membershipQuerySucceeded: Bool,
        windowOnTargetSpace: Bool
    ) -> SeamRevealPreparation {
        guard case let .ready(spaceID) = availability,
              membershipQuerySucceeded else {
            return .refuse
        }
        return windowOnTargetSpace ? .reveal : .migrate(to: spaceID)
    }

    /// Final commit gate immediately before deminimize/activation. Membership
    /// alone is insufficient: the owning display must still be showing the
    /// same destination Space that was resolved at interaction time.
    public static func mayCommitSeamReveal(
        targetSpaceID: UInt64,
        currentDisplaySpaceID: UInt64,
        membershipConfirmed: Bool
    ) -> Bool {
        targetSpaceID != 0
            && currentDisplaySpaceID == targetSpaceID
            && membershipConfirmed
    }

    public enum MoveReadback: Equatable {
        case confirmed, waiting, destinationChanged, membershipUnreadable, timedOut
    }

    /// A queued main-thread poll can run well after its deadline. A late
    /// positive read must not complete the old move or authorize activation.
    public static func moveReadback(
        target: UInt64, availability: SeamSpaceAvailability, membership: Bool?,
        now: TimeInterval, deadline: TimeInterval
    ) -> MoveReadback {
        guard target != 0, availability == .ready(spaceID: target) else { return .destinationChanged }
        guard let membership else { return .membershipUnreadable }
        guard now <= deadline else { return .timedOut }
        if membership { return .confirmed }
        return now < deadline ? .waiting : .timedOut
    }

    /// A Space notification can arrive after AX deminimization succeeds but
    /// before the next-main-turn expand commit. Cancellation follows the live
    /// transaction, phase, and current AX state; it must not depend on the old
    /// minimize-ownership bit, which is necessarily false in that interval.
    public static func pendingSeamRevealCancellation(
        phase: StashSessionPhase,
        revealInFlight: Bool,
        uncommittedRestore: Bool = false,
        observedMinimized: @autoclosure () -> Bool?
    ) -> PendingSeamRevealCancellationAction {
        guard revealInFlight else { return .none }
        // A recovery can still have phase == expanded from its saved intent.
        // A true AX read can predate the submitted restore in either route.
        if uncommittedRestore { return .restoreCollapsedMinimizeThenClear }
        guard phase == .collapsed else { return .clearTransaction }
        guard observedMinimized() == true else {
            // An unreadable value is not evidence that a collapsed window is
            // safely hidden. Re-applying minimize is idempotent and fail-closed.
            return .restoreCollapsedMinimizeThenClear
        }
        return .clearTransaction
    }
}
