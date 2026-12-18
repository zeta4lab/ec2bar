import Foundation
import Network

public protocol ReachabilityChecking: Sendable {
    func isTCPReachable(host: String, port: UInt16, timeout: TimeInterval) async -> Bool
}

public struct TCPReachability: ReachabilityChecking, Sendable {
    public init() {}

    public func isTCPReachable(host: String, port: UInt16, timeout: TimeInterval = 3) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let box = ConnectionBox()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let conn = NWConnection(host: .init(host), port: nwPort, using: .tcp)
                box.setConnection(conn)

                let once = OnceFlag()
                let finish: @Sendable (Bool) -> Void = { ok in
                    guard once.claim() else { return }
                    box.cancelTimeout()
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    cont.resume(returning: ok)
                }

                let timeoutWork = DispatchWorkItem { finish(false) }
                box.setTimeout(timeoutWork)

                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        finish(true)
                    case .failed, .cancelled:
                        finish(false)
                    case .waiting(let error):
                        // Immediately fail on definitive host-not-found errors instead of waiting full timeout.
                        if case .dns(let dnsError) = error, dnsError == kDNSServiceErr_NoSuchRecord {
                            finish(false)
                        }
                    default:
                        break
                    }
                }

                conn.start(queue: .global(qos: .utility))
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
            }
        } onCancel: {
            box.cancelAll()
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

private final class ConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NWConnection?
    private var timeoutWork: DispatchWorkItem?

    func setConnection(_ connection: NWConnection) {
        lock.lock()
        self.connection = connection
        lock.unlock()
    }

    func setTimeout(_ work: DispatchWorkItem) {
        lock.lock()
        self.timeoutWork = work
        lock.unlock()
    }

    func cancelTimeout() {
        lock.lock()
        let work = timeoutWork
        timeoutWork = nil
        lock.unlock()
        work?.cancel()
    }

    func cancelAll() {
        lock.lock()
        let conn = connection
        let work = timeoutWork
        timeoutWork = nil
        lock.unlock()
        work?.cancel()
        conn?.cancel()
    }
}
