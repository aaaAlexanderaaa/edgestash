import ApplicationServices
import Foundation

/// Each PID has one serial lane. Idle lanes are retired immediately, including
/// when a terminated process's last outstanding request returns.
final class AXProcessLanes {
    enum Priority {
        case animation, interactive, discovery
        var timeout: Float {
            switch self {
            case .animation: return 0.15
            case .interactive: return 0.35
            case .discovery: return 0.5
            }
        }
    }
    private final class Lane {
        let queue: DispatchQueue
        var pending = 0
        var deferred: [ObjectIdentifier: () -> Void] = [:]
        init(pid: pid_t, key: DispatchSpecificKey<pid_t>) {
            queue = DispatchQueue(label: "edgestash.ax.\(pid)", qos: .userInitiated)
            queue.setSpecific(key: key, value: pid)
        }
    }
    private let setTimeout: (AXUIElement, Float) -> AXError
    var onIdleOnlyRejected: ((pid_t) -> Void)?

    init(setTimeout: @escaping (AXUIElement, Float) -> AXError = AXUIElementSetMessagingTimeout) {
        self.setTimeout = setTimeout
    }

    private let key = DispatchSpecificKey<pid_t>()
    private let workPriority = DispatchSpecificKey<Priority>()
    private let lock = NSLock()
    private var lanes: [pid_t: Lane] = [:]

    /// Advisory only. The subsequent access still has to reserve the lane.
    func hasPendingWork(pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lanes[pid] != nil
    }

    /// One final observation per binding, delivered on main after this
    /// reservation drains. A notification storm cannot grow an AX work queue.
    func deferIfBusy(pid: pid_t, owner: AnyObject, _ work: @escaping () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let lane = lanes[pid] else { return false }
        lane.deferred[ObjectIdentifier(owner)] = work
        return true
    }

    private func reserve(_ pid: pid_t, priority: Priority, idleOnly: Bool = false) -> Lane? {
        guard pid > 0, pid != getpid() else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let lane = lanes[pid] ?? Lane(pid: pid, key: key)
        // Coalesce excess discovery work; leave one slot for interactive work.
        guard lane.pending < (priority == .discovery ? 1 : 2), !idleOnly || lane.pending == 0 else { return nil }
        lane.pending += 1
        lanes[pid] = lane
        return lane
    }

    private func finish(_ lane: Lane, pid: pid_t) {
        lock.lock()
        lane.pending -= 1
        guard lane.pending == 0 else { lock.unlock(); return }
        lanes.removeValue(forKey: pid)
        let deferred = lane.deferred
        lock.unlock()
        if !deferred.isEmpty { DispatchQueue.main.async { deferred.values.forEach { $0() } } }
    }

    @discardableResult
    func enqueue(pid: pid_t, priority: Priority, _ work: @escaping () -> Void) -> Bool {
        enqueue(pid: pid, priority: priority, onMain: nil, work)
    }

    /// Release the lane before delivering the result. A batch can then yield
    /// to a foreground command between registrations for the same process.
    @discardableResult
    func enqueue<Value>(pid: pid_t, priority: Priority, onMain: ((Value) -> Void)?,
                        _ work: @escaping () -> Value) -> Bool {
        guard let lane = reserve(pid, priority: priority) else { return false }
        lane.queue.async(qos: priority == .discovery ? .utility : .userInitiated, flags: .enforceQoS) {
            lane.queue.setSpecific(key: self.workPriority, value: priority)
            let result = work()
            lane.queue.setSpecific(key: self.workPriority, value: nil)
            self.finish(lane, pid: pid)
            if let onMain { DispatchQueue.main.async { onMain(result) } }
        }
        return true
    }

    func access<T>(_ element: AXUIElement, priority: Priority = .interactive,
                   unavailable: T, configurationFailure: ((AXError) -> T)? = nil, _ work: () -> T) -> T {
        var pid: pid_t = 0
        let identified = AXUIElementGetPid(element, &pid)
        guard identified == .success else { return configurationFailure?(identified) ?? unavailable }
        guard pid > 0, pid != getpid() else { return unavailable }
        func configured() -> T {
            let timeout = (DispatchQueue.getSpecific(key: workPriority) ?? priority).timeout
            let status = setTimeout(element, timeout)
            guard status == .success else { return configurationFailure?(status) ?? unavailable }
            return work()
        }
        if let currentPID = DispatchQueue.getSpecific(key: key) {
            return currentPID == pid ? configured() : unavailable
        }
        // A main-thread transaction must not wait behind a stalled discovery.
        let mainThread = Thread.isMainThread
        guard let lane = reserve(pid, priority: priority, idleOnly: mainThread) else {
            if mainThread { onIdleOnlyRejected?(pid) }
            return unavailable
        }
        defer { finish(lane, pid: pid) }
        return lane.queue.sync { configured() }
    }
}
