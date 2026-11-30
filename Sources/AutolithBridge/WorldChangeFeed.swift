import Foundation
import BridgeCore

/// Follows the world server's read-only change feed, the `:watch-world` subscription
/// Autolith's own sidebar uses. A `(:world-changed ...)` packet says that something in
/// the world changed, not what, so observers re-read what they show. While the feed is
/// down, `connected` is false and observers poll instead.
final class WorldChangeFeed: @unchecked Sendable {
    typealias Endpoint = DaemonConnection.Endpoint

    private let lock = NSLock()
    private let endpoint: () throws -> Endpoint
    private var currentGeneration: UInt64 = 0
    private var isConnected = false
    private var observers: [UUID: () -> Void] = [:]
    private var started = false

    init(endpoint: @escaping () throws -> Endpoint) { self.endpoint = endpoint }

    /// The world listens on a new port each time it starts, so the record is read for every connection.
    convenience init(record: URL) {
        self.init { try DaemonConnection.endpoint(record: record) }
    }

    /// Advances with every change notice and every attachment, since changes may have been missed while detached.
    var generation: UInt64 { lock.lock(); defer { lock.unlock() }; return currentGeneration }
    var connected: Bool { lock.lock(); defer { lock.unlock() }; return isConnected }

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
            update(connected: false)
            Thread.sleep(forTimeInterval: delay)
            delay = min(30, delay * 2)
        }
    }

    private func follow(onAttached: () -> Void) throws {
        let endpoint = try endpoint()
        let connection = try DaemonConnection(port: endpoint.port)
        try connection.send(Self.request(token: endpoint.token))
        try connection.setReceiveTimeout(seconds: 10)
        let greeting = try ManagementForm.parse(Data(connection.receive().utf8))
        guard DaemonConnection.head(greeting) == ":ATTACHED" else {
            throw BridgeError.invalid("The world refused the change feed: "
                                      + (DaemonConnection.value(greeting, ":MESSAGE")?.string ?? "no reason given"))
        }
        // Quiet worlds stay silent for hours; the world closes the socket when it stops.
        try connection.setReceiveTimeout(seconds: 0)
        update(connected: true)
        onAttached()
        while true {
            guard try connection.receive().hasPrefix("(:WORLD-CHANGED") else {
                throw BridgeError.invalid("Unexpected world change packet.")
            }
            update(changed: true)
        }
    }

    private func update(connected: Bool? = nil, changed: Bool = false) {
        lock.lock()
        let wasConnected = isConnected
        if let connected { isConnected = connected }
        if changed || (isConnected && !wasConnected) { currentGeneration &+= 1 }
        let handlers = changed || isConnected != wasConnected ? Array(observers.values) : []
        lock.unlock()
        handlers.forEach { $0() }
    }

    static func request(token: String) -> String {
        DaemonConnection.request(token: token, operation: "watch-world", arguments: "(:name \"autolith-bridge\" :approves-p nil)")
    }
}
