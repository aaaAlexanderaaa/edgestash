import ApplicationServices
import Foundation

/// Each PID has one serial lane. Idle lanes are retired immediately, including
/// when a terminated process's last outstanding request returns.
final class AXProcessLanes {
    enum Priority {
        case interactive, discovery
        var timeout: Float { self == .interactive ? 0.15 : 0.5 }
    }
    private final class Lane {
        let queue: DispatchQueue
        var pending = 0
        init(pid: pid_t, key: DispatchSpecificKey<pid_t>) {
            queue = DispatchQueue(label: "edgestash.ax.\(pid)", qos: .userInitiated)
            queue.setSpecific(key: key, value: pid)
        }
    }
    private let setTimeout: (AXUIElement, Float) -> AXError

    init(setTimeout: @escaping (AXUIElement, Float) -> AXError = AXUIElementSetMessagingTimeout) {
        self.setTimeout = setTimeout
    }

    private let key = DispatchSpecificKey<pid_t>()
    private let workPriority = DispatchSpecificKey<Priority>()
    private let lock = NSLock()
    private var lanes: [pid_t: Lane] = [:]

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
        defer { lock.unlock() }
        lane.pending -= 1
        if lane.pending == 0 { lanes.removeValue(forKey: pid) }
    }

    @discardableResult
    func enqueue(pid: pid_t, priority: Priority, _ work: @escaping () -> Void) -> Bool {
        guard let lane = reserve(pid, priority: priority) else { return false }
        lane.queue.async(qos: priority == .discovery ? .utility : .userInitiated, flags: .enforceQoS) {
            lane.queue.setSpecific(key: self.workPriority, value: priority)
            defer {
                lane.queue.setSpecific(key: self.workPriority, value: nil)
                self.finish(lane, pid: pid)
            }
            work()
        }
        return true
    }

    func access<T>(_ element: AXUIElement, priority: Priority = .interactive,
                   unavailable: T, _ work: () -> T) -> T {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0, pid != getpid() else { return unavailable }
        func configured() -> T {
            let timeout = (DispatchQueue.getSpecific(key: workPriority) ?? priority).timeout
            guard setTimeout(element, timeout) == .success else { return unavailable }
            return work()
        }
        if let currentPID = DispatchQueue.getSpecific(key: key) {
            return currentPID == pid ? configured() : unavailable
        }
        // A main-thread transaction must not wait behind a stalled discovery.
        guard let lane = reserve(pid, priority: priority, idleOnly: Thread.isMainThread) else { return unavailable }
        defer { finish(lane, pid: pid) }
        return lane.queue.sync { configured() }
    }
}
