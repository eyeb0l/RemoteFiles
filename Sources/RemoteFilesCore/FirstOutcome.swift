import Foundation

/// Delivers whichever comes first: the operation's result, its deadline, or caller cancellation.
/// A result that arrives before anything waits for it is kept; later ones are ignored.
package final class FirstOutcome<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?
    package init() {}
    package var isResolved: Bool { lock.lock(); defer { lock.unlock() }; return result != nil }
    package func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        guard let result else { self.continuation = continuation; lock.unlock(); return }
        lock.unlock()
        continuation.resume(with: result)
    }
    @discardableResult package func resolve(_ value: Result<T, Error>) -> Bool {
        lock.lock()
        guard result == nil else { lock.unlock(); return false }
        result = value
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: value)
        return true
    }
}
