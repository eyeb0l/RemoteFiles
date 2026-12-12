// Added to each app entry point in the lab snapshot only. XCTest launches the UI
// runner and the foreground app in separate processes.
import UIKit
import notify

@MainActor
private final class DeviceLabIdleTimer: NSObject {
    static let shared = DeviceLabIdleTimer()
    private var deadline: ContinuousClock.Instant?
    private var previous: Bool?
    private var token = NOTIFY_TOKEN_INVALID

    private override init() {
        super.init()
        let environment = ProcessInfo.processInfo.environment
        guard environment["REMOTEFILES_DEVICE_LAB"] == "1",
              let seconds = environment["REMOTEFILES_LAB_TIMEOUT"].flatMap(Int.init), seconds > 0 else { return }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(activate), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(restore), name: UIApplication.willResignActiveNotification, object: nil)
        // A failed UI run can leave the app open. Release it on teardown, with
        // the run timeout as a backstop if the Mac disconnects.
        notify_register_dispatch("dev.iris.devicelab.testsEnded", &token, .main) { [self] _ in
            finish()
        }
        let expiry = ContinuousClock.now + .seconds(seconds)
        deadline = expiry
        Task {
            try? await Task.sleep(until: expiry, clock: .continuous)
            finish()
        }
    }

    @objc private func activate() {
        // The process may resume after the deadline before the sleeping task gets to run.
        guard let deadline, ContinuousClock.now < deadline else { finish(); return }
        let app = UIApplication.shared
        if previous == nil { previous = app.isIdleTimerDisabled }
        app.isIdleTimerDisabled = true
    }

    @objc private func restore() {
        guard let previous else { return }
        UIApplication.shared.isIdleTimerDisabled = previous
        self.previous = nil
    }

    private func finish() {
        deadline = nil
        NotificationCenter.default.removeObserver(self)
        if token != NOTIFY_TOKEN_INVALID {
            notify_cancel(token)
            token = NOTIFY_TOKEN_INVALID
        }
        restore()
    }
}
