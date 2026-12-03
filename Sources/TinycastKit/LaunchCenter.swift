import Foundation
import AppKit

/// The seam that makes the deadlock testable.
public protocol LaunchExecuting: AnyObject {
    /// Must return promptly. The completion may arrive later, never, or twice — the
    /// LaunchCenter ignores everything after the first result.
    func open(_ target: LaunchTarget, completion: @escaping (Result<Void, LaunchError>) -> Void)
}

/// Real launch path. Every call is asynchronous and independent: no shared queue,
/// no synchronous XPC round-trip that another launch could wait behind.
public final class WorkspaceExecutor: LaunchExecuting {
    public init() {}

    public func open(_ target: LaunchTarget, completion: @escaping (Result<Void, LaunchError>) -> Void) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let workspace = NSWorkspace.shared
        let handler: (NSRunningApplication?, Error?) -> Void = { _, error in
            if let error {
                completion(.failure(.failed(error.localizedDescription)))
            } else {
                completion(.success(()))
            }
        }
        switch target {
        case .application(let url):
            workspace.openApplication(at: url, configuration: config, completionHandler: handler)
        case .file(let url), .url(let url):
            workspace.open(url, configuration: config, completionHandler: handler)
        }
    }
}

/// Runs launches one request at a time in the sense that each has its own timer and
/// its own completion, but never in the sense that one can block another. Pure
/// Foundation, no AppKit, so the checks can drive it.
public final class LaunchCenter {

    public struct Pending: Identifiable, Equatable {
        public let id: UUID
        public let label: String
        public let startedAt: Date
    }

    /// Called on the main thread whenever state changes.
    public var onChange: (() -> Void)?
    public private(set) var pending: [Pending] = []
    public private(set) var lastFailure: String?
    public private(set) var lastSuccess: String?

    private let executor: LaunchExecuting
    public let timeout: TimeInterval
    private let timers = DispatchQueue(label: "com.xapqrt.tinycastnative.launch-timers", attributes: .concurrent)
    private let stateLock = NSLock()
    private var completions: [UUID: (Result<Void, LaunchError>) -> Void] = [:]

    public init(executor: LaunchExecuting = WorkspaceExecutor(), timeout: TimeInterval = 4.0) {
        self.executor = executor
        self.timeout = timeout
    }

    /// Starts a launch and returns immediately. The returned id can be used to
    /// observe completion through `completion`.
    @discardableResult
    public func launch(_ target: LaunchTarget, label: String,
                       completion: ((Result<Void, LaunchError>) -> Void)? = nil) -> UUID {
        let id = UUID()
        let started = Date()

        stateLock.lock()
        pending.append(Pending(id: id, label: label, startedAt: started))
        if let completion { completions[id] = completion }
        stateLock.unlock()
        notify()

        // One independent timer per request. If this launch wedges, only this
        // request's timer fires; the next launch starts its own.
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.finish(id: id, label: label, result: .failure(.timedOut(seconds: self.timeout)))
        }
        timers.asyncAfter(deadline: .now() + timeout, execute: timer)

        // The executor is called off the caller's thread so a slow executor can
        // never stall the UI or the next request.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.executor.open(target) { [weak self] result in
                guard let self else { return }
                timer.cancel()
                self.finish(id: id, label: label, result: result)
            }
        }
        return id
    }

    /// Debug seam for the running app: a request that never reaches an executor.
    /// It shares the same per-request state and timer as a real launch, so the
    /// timeout path and "the launcher stays usable" can be observed by hand.
    @discardableResult
    public func injectHang(label: String) -> UUID {
        let id = UUID()
        stateLock.lock()
        pending.append(Pending(id: id, label: label, startedAt: Date()))
        stateLock.unlock()
        notify()
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.finish(id: id, label: label, result: .failure(.timedOut(seconds: self.timeout)))
        }
        timers.asyncAfter(deadline: .now() + timeout, execute: timer)
        return id
    }

    /// Test seam: drop a pending request without touching the executor.
    public func cancelAll() {
        stateLock.lock()
        pending.removeAll()
        let callbacks = completions
        completions.removeAll()
        stateLock.unlock()
        callbacks.forEach { $0.value(.failure(.failed("Cancelled"))) }
        notify()
    }

    private func finish(id: UUID, label: String, result: Result<Void, LaunchError>) {
        stateLock.lock()
        guard let index = pending.firstIndex(where: { $0.id == id }) else {
            stateLock.unlock()
            return          // already finished: timeout vs completion race
        }
        pending.remove(at: index)
        let callback = completions.removeValue(forKey: id)
        switch result {
        case .success:
            lastFailure = nil
            lastSuccess = label
        case .failure(let error):
            lastFailure = "\(label): \(error.localizedDescription)"
        }
        stateLock.unlock()
        callback?(result)
        notify()
    }

    private func notify() {
        if Thread.isMainThread {
            onChange?()
        } else {
            DispatchQueue.main.async { [weak self] in self?.onChange?() }
        }
    }

    public var pendingCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return pending.count
    }

    public var failureMessage: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastFailure
    }
}
