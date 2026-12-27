import XCTest

struct WaitTimedOut: Error {}

/// Waits for something that has to happen, and ends the test at the caller's line if it doesn't.
///
/// The limit only decides how long a failing run takes, so it allows for a loaded three-core runner: the first
/// screen drawn after a simulator boots, or one switch of a long document, can take many seconds there. Pass a
/// shorter limit only when the time is what the test checks. The condition is tried once more after the limit,
/// in case the host stalled.
///
/// It runs on the caller's actor, so nothing there can change between the condition being met and the next line.
func waitUntil(_ what: @autoclosure () -> String = "the condition was never met", within limit: Duration = .seconds(60),
               every interval: Duration = .milliseconds(10), isolation: isolated (any Actor)? = #isolation,
               file: StaticString = #filePath, line: UInt = #line, _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        let started = ContinuousClock.now
        if try await condition() { return }
        // A condition that walks a large view tree must leave the main thread time to change it.
        let cost = ContinuousClock.now - started
        try await Task.sleep(for: min(max(interval, cost * 2), .milliseconds(100)))
    }
    if try await condition() { return }
    // Recorded here because XCTest can replace an error thrown from a hosted test with a later one.
    XCTFail("Timed out waiting: " + what(), file: file, line: line)
    throw WaitTimedOut()
}
