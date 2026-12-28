import os

/// What a `@Sendable` callback reported, in order.
final class LockedList<Element: Sendable>: Sendable {
    private let stored = OSAllocatedUnfairLock(initialState: [Element]())
    var values: [Element] { stored.withLock { $0 } }
    func add(_ value: Element) { stored.withLock { $0.append(value) } }
}

final class LockedCount: Sendable {
    private let stored = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { stored.withLock { $0 } }
    func increment() { add(1) }
    /// Returns the new total.
    @discardableResult func add(_ amount: Int) -> Int { stored.withLock { $0 += amount; return $0 } }
}

final class LockedTestFlag: Sendable {
    private let stored = OSAllocatedUnfairLock(initialState: false)
    var isSet: Bool { stored.withLock { $0 } }
    /// Returns true only for the first caller.
    func setOnce() -> Bool { stored.withLock { defer { $0 = true }; return !$0 } }
}
