import Foundation
import BridgeCore

/// A read-only native subscription for changes to Autolith's catalogue.
/// While disconnected, observers fall back to periodic status requests.
final class WorldChangeFeed: @unchecked Sendable {
    typealias Endpoint = DaemonConnection.Endpoint

    private let lock = NSLock()
    private let endpoint: () throws -> Endpoint
    private var currentGeneration: UInt64 = 0
    private var activeEndpoint: Endpoint?
    private var observers: [UUID: () -> Void] = [:]
    private var started = false

    init(endpoint: @escaping () throws -> Endpoint) { self.endpoint = endpoint }

    /// Advances with every change notice and every attachment, since changes may have been missed while detached.
    var generation: UInt64 { lock.lock(); defer { lock.unlock() }; return currentGeneration }
    var connectedEndpoint: Endpoint? { lock.lock(); defer { lock.unlock() }; return activeEndpoint }
    var connected: Bool { connectedEndpoint != nil }

    /// HANDLER runs on the feed's thread after each generation or connection change.
    /// Keep it short and continue on your own queue.
    func observe(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        lock.lock(); observers[id] = handler; lock.unlock()
        return id
    }

    /// Runs HANDLER on the serial QUEUE after changes, at most once per INTERVAL, and once more
    /// after the last change of a burst.
    @discardableResult
    func observe(atMostEvery interval: TimeInterval, on queue: DispatchQueue, _ handler: @escaping () -> Void) -> UUID {
        var scheduled = false
        var last = DispatchTime(uptimeNanoseconds: 0)
        return observe {
            queue.async {
                guard !scheduled else { return }
                scheduled = true
                queue.asyncAfter(deadline: max(.now(), last + interval)) {
                    scheduled = false
                    last = .now()
                    handler()
                }
            }
        }
    }

    func removeObserver(_ id: UUID) {
        lock.lock(); observers[id] = nil; lock.unlock()
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        let thread = Thread { [self] in run() }
        thread.name = "World change feed"
        thread.start()
    }

    private func run() {
        var delay: TimeInterval = 1
        var reported = false
        while true {
            do {
                try follow {
                    delay = 1; reported = false
                    fputs("Following the world change feed.\n", stderr)
                }
            } catch {
                if !reported {
                    fputs("World change feed unavailable, polling instead: \(error.localizedDescription)\n", stderr)
                    reported = true
                }
            }
            Thread.sleep(forTimeInterval: delay)
            delay = min(30, delay * 2)
        }
    }

    func follow(onAttached: () -> Void) throws {
        let endpoint = try endpoint()
        let connection = try DaemonConnection(endpoint)
        _ = try connection.subscribe()
        update(connectedTo: endpoint)
        defer { update(connectedTo: nil) }
        onAttached()
        while true {
            guard case .event(let topic, _) = try connection.next() else {
                throw BridgeError.invalid("Unexpected world change reply.")
            }
            if topic == ":world-changed" { update(connectedTo: endpoint) }
        }
    }

    private func update(connectedTo endpoint: Endpoint?) {
        lock.lock()
        activeEndpoint = endpoint
        if endpoint != nil { currentGeneration &+= 1 }
        let handlers = Array(observers.values)
        lock.unlock()
        handlers.forEach { $0() }
    }
}
