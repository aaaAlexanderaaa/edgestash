import Foundation

public struct SpringPortalPolicy {
    public enum Payload { case file, image, text, window, unsupported }

    public enum State: Equatable {
        case idle
        case hoveringDrag(String, since: TimeInterval)
        case sprungOpen(String)
        case awaitingReturn(String, releaseAt: TimeInterval)
    }

    public enum Action: Equatable { case peek(String), collapse(String) }
    public private(set) var state: State = .idle
    public init() {}

    public static func springDelay(_ seconds: TimeInterval) -> TimeInterval {
        seconds.isFinite ? min(0.8, max(0.3, seconds)) : 0.45
    }

    public static func returnDelay(_ seconds: TimeInterval) -> TimeInterval {
        seconds.isFinite ? min(3, max(1, seconds)) : 1.6
    }

    public mutating func hover(sessionID: String, payload: Payload, now: TimeInterval) {
        switch payload {
        case .window, .unsupported:
            if case .hoveringDrag = state { state = .idle }
            return
        case .file, .image, .text:
            break
        }
        switch state {
        case .sprungOpen: return
        case let .hoveringDrag(id, _) where id == sessionID: return
        default: state = .hoveringDrag(sessionID, since: now)
        }
    }

    public mutating func leave(sessionID: String) {
        if case let .hoveringDrag(id, _) = state, id == sessionID { state = .idle }
    }

    public mutating func springIfDue(sessionID: String, now: TimeInterval, delay: TimeInterval = 0.45) -> Action? {
        guard case let .hoveringDrag(id, since) = state, id == sessionID,
              now >= since + Self.springDelay(delay) else { return nil }
        state = .sprungOpen(id)
        return .peek(id)
    }

    public mutating func release(now: TimeInterval, autoReturn: Bool) {
        switch state {
        case let .sprungOpen(id): state = autoReturn ? .awaitingReturn(id, releaseAt: now) : .idle
        case .hoveringDrag: state = .idle
        case .idle, .awaitingReturn: break
        }
    }

    public mutating func returnIfDue(sessionID: String, now: TimeInterval, delay: TimeInterval = 1.6,
                                     pointerOutside: Bool, canCollapse: Bool) -> Action? {
        guard case let .awaitingReturn(id, releaseAt) = state, id == sessionID,
              now >= releaseAt + Self.returnDelay(delay) else { return nil }
        state = .idle
        return pointerOutside && canCollapse ? .collapse(id) : nil
    }

    public mutating func interact(sessionID: String) {
        switch state {
        case .sprungOpen(sessionID), .awaitingReturn(sessionID, _): state = .idle
        default: break
        }
    }

    public mutating func cancel() { state = .idle }
}
