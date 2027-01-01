import XCTest

extension XCUIApplication {
    /// Launches without Xcode's synchronous console mirroring of unified logs, which can block
    /// the app's main thread while it answers XCTest queries; see RemoteFilesUITests.swift.
    static func underTest() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["OS_ACTIVITY_DT_MODE"] = "NO"
        app.launchEnvironment["VOICEOVER_TOUCH_LOG"] = VoiceOverChecks.touchLogPath
        return app
    }
}

@MainActor final class VoiceOverChecks: XCTestCase {
    func testLongJSONAndSVGHaveReadOnlyVoiceOverPreviews() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]
        let focusLog = recordFocus(of: app)
        app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let json = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Long lines.json,")).firstMatch
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        // Denser rows can leave this one at the very bottom, where a double-tap lands in the home
        // indicator's gesture area and opens nothing. Bring it well clear with short drags.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0..<8 {
            if json.exists && json.isHittable && json.frame.maxY < app.frame.maxY - 120 { break }
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(json.exists && json.isHittable && json.frame.maxY < app.frame.maxY - 120, app.debugDescription)
        // Enable VoiceOver before each preview opens so the screen change
        // establishes focus. Rows are staged in touch mode, then a VoiceOver
        // tap focuses the row and a double-tap opens it.
        try withVoiceOver {
            try open(json, focusLog: focusLog)
            XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 15))
            waitForFocusToSettle(focusLog)
            let utterances = try speech("LONG JSON", limit: 15)
            XCTAssertTrue(utterances.contains { $0.contains("Local preview sample") || $0.contains("Source text") })
            XCTAssertFalse(utterances.contains { $0.localizedCaseInsensitiveContains("double-tap to edit") })
            capture("VoiceOver bounded JSON", app)
            assertFocusReadTheStartOfLongJSON(focusLog)
        }
        app.navigationBars.buttons["Projects"].tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10), app.debugDescription)
        let svg = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Icon.svg,")).firstMatch
        // Returning from JSON can retain a later row at the top of the virtualized
        // list. Stage that position deliberately so this regression always covers
        // finding SVG above the viewport, rather than relying on a scroll reset.
        let last = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Weekly review.md,")).firstMatch
        for _ in 0..<6 { if last.exists && last.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(last.exists && last.isHittable, app.debugDescription)
        // Denser rows can leave the SVG row in view at the end of the list; the search below still has
        // to find it wherever it is.
        for _ in 0..<6 { if svg.exists && svg.isHittable { break }; app.swipeDown() }
        XCTAssertTrue(svg.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(svg.isHittable, app.debugDescription)
        try withVoiceOver {
            try open(svg, focusLog: focusLog)
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "Rendered SVG image").firstMatch.waitForExistence(timeout: 15))
            // That element exists, hidden from VoiceOver, while the placeholder stands in for it. When the
            // placeholder goes, VoiceOver moves from it to the image, and a swipe before that move skips
            // the image; see "SVG placeholder focus" in docs/CI_HISTORY.md.
            let preparing = app.descendants(matching: .any).matching(identifier: "Preparing image…").firstMatch
            XCTAssertTrue(preparing.waitForNonExistence(timeout: 30), app.debugDescription)
            waitForFocusToSettle(focusLog, leaving: "Preparing image…")
            printFocusLog(focusLog)
            let utterances = try speech("SVG", limit: 15)
            XCTAssertTrue(utterances.contains { $0.contains("Rendered SVG image") && $0.contains("Icon.svg") })
            XCTAssertTrue(utterances.contains { $0.contains("Source") && $0.contains("Button") })
            capture("VoiceOver SVG rendered preview", app)
            // Stay in VoiceOver so switching modes keeps an established focus.
            // The reading modes sit in the bottom bar, after the document.
            try focus("Source Button", name: "svg source", limit: 20)
            try activate(app.buttons["Source"], named: "Source") { app.textViews["Bounded source text"].exists }
            XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 10))
            let source = try speech("SVG SOURCE", limit: 15)
            XCTAssertFalse(source.contains { $0.localizedCaseInsensitiveContains("double-tap to edit") })
            capture("VoiceOver SVG source", app)
        }
    }
    private var originalVoiceOver = false
    private var awaitingFirstSpeech = false
    private var focusLogPath: String?
    fileprivate nonisolated static let touchLogPath = "/private/tmp/remotefiles-voiceover-touches-\(UUID().uuidString).log"
    override class func tearDown() {
        try? FileManager.default.removeItem(atPath: touchLogPath)
        super.tearDown()
    }
    /// Budgeted for vot at full CPU on a loaded runner; see "First VoiceOver speech" in docs/CI_HISTORY.md.
    private let firstSpeechTimeout: TimeInterval = 30
    private var service: XCUIVoiceOverService { XCUIDevice.shared.voiceOverService }
    private static var launchedOnce = false
    override func setUpWithError() throws {
        continueAfterFailure = true
        originalVoiceOver = service.isEnabled
        addTeardownBlock { [originalVoiceOver] in
            let service = XCUIDevice.shared.voiceOverService
            if originalVoiceOver { try service.enable() } else { try service.disable() }
            XCTAssertEqual(service.isEnabled, originalVoiceOver)
            print("VO TEARDOWN RESTORED enabled=\(service.isEnabled), original=\(originalVoiceOver)")
        }
        // Every journey starts in touch mode and enables VoiceOver itself. A method that exceeds its
        // time allowance is killed before this teardown runs, leaving VoiceOver on for the next one,
        // whose touch taps would then only move focus (docs/CI_HISTORY.md, 17 November 2026).
        if originalVoiceOver { try service.disable() }
        print("VO SETUP original=\(originalVoiceOver)")
        // The lane's first launch is cold. Made just after a journey switches VoiceOver on, it took 18
        // to 73 seconds on hosted runners and once outlasted XCTest's launch timeout, where the UI
        // lane's first launch takes 8 to 15. Pay for it here, with VoiceOver still off
        // (docs/CI_HISTORY.md, 20 November 2026).
        if !Self.launchedOnce {
            Self.launchedOnce = true
            let start = Date()
            let app = XCUIApplication.underTest(); app.launchArguments = ["--missing-image-fixture"]
            app.launch(); app.terminate()
            print("VO WARM LAUNCH took \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        }
    }
    /// VoiceOver's speech can lag its focus, so a traversal that matters reads this as well.
    private func recordFocus(of app: XCUIApplication) -> String {
        let path = "/private/tmp/remotefiles-voiceover-focus-\(UUID().uuidString).log"
        app.launchEnvironment["VOICEOVER_FOCUS_LOG"] = path
        focusLogPath = path
        addTeardownBlock { @MainActor in
            self.printFocusLog(path)
            let requests = path + ".requests"
            if let log = try? String(contentsOfFile: requests, encoding: .utf8), !log.isEmpty { print(log) }
            try? FileManager.default.removeItem(atPath: requests)
            try? FileManager.default.removeItem(atPath: path)
        }
        return path
    }
    private func focusLogText(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    /// Printed in every teardown. A method that exceeds its time allowance is killed before that, so the
    /// journeys most in need of the log also print it part way.
    private func printFocusLog(_ path: String) { print("VO FOCUS LOG\n\(focusLogText(path))VO FOCUS LOG END") }
    /// A reader moves slower than this test can. Traversing while the reader still names where
    /// to start races that move, and a swipe during it can be lost; see "Reader loading focus".
    /// `placeholder` names an element that has gone but may still hold focus, which is not settled.
    /// Quiet outlasts the reader's two corrections of a landing partway through, about 4 s in CI.
    private func waitForFocusToSettle(_ path: String, leaving placeholder: String? = nil) {
        let quiet: TimeInterval = 6, deadline = Date().addingTimeInterval(45)
        var log = "", changed = Date()
        func onPlaceholder() -> Bool {
            guard let placeholder, let last = log.split(separator: "\n").last else { return false }
            return last.contains("label='\(placeholder)'")
        }
        while Date() < deadline, Date().timeIntervalSince(changed) < quiet || onPlaceholder() {
            let current = focusLogText(path)
            if current != log { log = current; changed = Date() }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
    private func assertFocusReadTheStartOfLongJSON(_ path: String, file: StaticString = #filePath, line: UInt = #line) {
        printFocusLog(path)
        let log = focusLogText(path)
        // The document's lines, in the order VoiceOver focused them. A line's text is its value.
        let lines = log.split(separator: "\n").compactMap { entry -> String? in
            guard entry.contains("Paragraph"), let value = entry.range(of: "value='"),
                  let end = entry.range(of: "' label=") else { return nil }
            return String(entry[value.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        let start = lines.indices.dropLast(2).contains {
            lines[$0] == "{" && lines[$0 + 1].hasPrefix("\"version\"") && lines[$0 + 2].hasPrefix("\"prompt\"")
        }
        XCTAssertTrue(start, "VoiceOver must read the document from its first line: \(lines)", file: file, line: line)
    }
    /// Assert the destination focus itself, without moving it or trusting stale speech.
    private func assertReaderLanding(_ path: String, after offset: Int, title: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        func isTop(_ entry: String) -> Bool {
            entry.contains("label='Reading document…'") || entry.contains("UIAccessibilityBackButtonElement")
                || (entry.contains("label='\(title)'") && entry.contains("header=true"))
        }
        let deadline = Date().addingTimeInterval(30)
        var first: String?, landed: String?
        var latest = "no destination focus event"
        while Date() < deadline {
            let entries = focusLogText(path).split(separator: "\n")
                .dropFirst(offset).map(String.init).filter { !$0.contains("label='\(title),") }
            if first == nil { first = entries.first }
            if let last = entries.last { latest = last }
            // Navigation can briefly relocate focus before the app's targeted post is delivered.
            // Require the actual hand-off to the top; merely leaving the old row is insufficient.
            landed = entries.first(where: isTop)
            if landed != nil { break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        print("VO READER INITIAL \(title): \(first ?? "no destination focus event")")
        print("VO READER LANDING \(title): \(landed ?? latest)")
        guard landed != nil else {
            XCTFail("Reader did not complete its hand-off to the top: \(latest)", file: file, line: line)
            throw NSError(domain: "VoiceOverReaderLanding", code: 1)
        }
        waitForFocusToSettle(path, leaving: "Reading document…")
        let settled = focusLogText(path)
            .split(separator: "\n").last.map(String.init) ?? "no focus event"
        print("VO READER SETTLED \(title): \(settled)")
        guard isTop(settled), !settled.contains("label='Reading document…'") else {
            XCTFail("Loaded reader must keep focus at its top, before traversal: \(settled)", file: file, line: line)
            throw NSError(domain: "VoiceOverReaderLanding", code: 2)
        }
    }
    private func focusEventCount(_ path: String) -> Int {
        focusLogText(path).split(separator: "\n").count
    }
    private func withVoiceOver(_ body: () throws -> Void) throws {
        defer {
            do {
                try service.disable()
                XCTAssertFalse(service.isEnabled)
            } catch { XCTFail("VoiceOver restore failed: \(error)") }
        }
        try service.enable()
        awaitingFirstSpeech = true
        try body()
    }
    /// The speech to start a traversal from. enable() returns before VoiceOver's `vot` process
    /// can answer, and currentSpeech() does not wait: it reads vot's last phrase and fails with
    /// noSpeech within about a second if vot has not spoken or is too busy to reply. So the first
    /// read of each session waits until vot answers. A failure after that is reported at once.
    private func startingSpeech() throws -> String {
        guard awaitingFirstSpeech else { return try service.currentSpeech().utterance }
        awaitingFirstSpeech = false
        let start = Date()
        var reads = 0, longestRead: TimeInterval = 0
        while true {
            let requested = Date()
            reads += 1
            do {
                let utterance = try service.currentSpeech().utterance
                print("VO FIRST SPEECH after \(String(format: "%.1f", Date().timeIntervalSince(start))) s: \(utterance)")
                return utterance
            } catch XCUIVoiceOverService.Error.noSpeech {
                let now = Date()
                longestRead = max(longestRead, now.timeIntervalSince(requested))
                if now.timeIntervalSince(start) >= firstSpeechTimeout {
                    let focus = focusLogPath.map { path in
                        (try? String(contentsOfFile: path, encoding: .utf8))?
                            .split(separator: "\n").last.map(String.init) ?? "no recorded focus"
                    } ?? "focus not recorded for this fixture"
                    let timing = String(format: "%d reads over %.1f s, longest %.1f s", reads, now.timeIntervalSince(start), longestRead)
                    let message = "VoiceOver gave no speech within \(Int(firstSpeechTimeout)) s of starting: \(service.debugDescription), \(timing), last focus: \(focus)"
                    throw NSError(domain: "VoiceOverNeverSpoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
    }
    private func speech(_ name: String, limit: Int = 65) throws -> [String] {
        var result: [String] = []
        let current = try startingSpeech()
        print("VO \(name) CURRENT: \(current)")
        result.append(current)
        var duplicates = 0
        for index in 0..<limit {
            let value = try service.moveForward().utterance
            print("VO \(name) \(index): \(value)")
            duplicates = value == result.last ? duplicates + 1 : 0
            result.append(value)
            if duplicates >= 2 { break }
        }
        return result
    }
    @discardableResult
    private func focus(_ contains: String, name: String, limit: Int = 35, backward: Bool = false) throws -> String {
        var value = try startingSpeech()
        var previous = ""
        var duplicates = 0
        for _ in 0..<limit {
            print("VO FOCUS \(name): \(value)")
            if value.localizedCaseInsensitiveContains(contains) { return value }
            previous = value
            if backward { value = try service.moveBackward().utterance }
            else { value = try service.moveForward().utterance }
            duplicates = value == previous ? duplicates + 1 : 0
            if duplicates >= 2 { break }
        }
        throw NSError(domain: "VoiceOverTargetNotReached", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not reach \(contains) in bounded \(name) traversal"])
    }
    /// Taps `element`, so that VoiceOver focuses it, and returns what VoiceOver says for it.
    private func touch(_ element: XCUIElement, named label: String) throws -> String {
        var focused = ""
        for _ in 1...4 {
            // A tap before VoiceOver answers is an ordinary tap, which opens the row too soon. iOS 27.2
            // first says "VoiceOver on", before anything in the app has focus.
            var spoken = try startingSpeech()
            let answered = Date().addingTimeInterval(firstSpeechTimeout)
            while spoken == "VoiceOver on", Date() < answered {
                Thread.sleep(forTimeInterval: 0.25)
                if let value = try? service.currentSpeech().utterance { spoken = value }
            }
            let leaked = leakedTouches
            element.tap()
            // Speech keeps the previous phrase until VoiceOver handles the tap, and then can be read part
            // way through the new one. A double tap made before it has got to "Button" opens nothing. A
            // touch that also reached the app can cut the phrase short for good.
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline, leakedTouches == leaked {
                if let value = try? service.currentSpeech().utterance { focused = value }
                if focused.localizedCaseInsensitiveContains(label), focused.contains("Button") { return focused }
                Thread.sleep(forTimeInterval: 0.25)
            }
            guard leakedTouches > leaked else { break }
            try restartVoiceOver("a tap on \(label)")
        }
        throw NSError(domain: "VoiceOverTargetNotReached", code: 1, userInfo: [NSLocalizedDescriptionKey: "Tapping \(label) left VoiceOver on \(focused)"])
    }
    /// Touches the simulator gave to the app although VoiceOver was on. The app records them.
    private var leakedTouches: Int {
        (try? String(contentsOfFile: Self.touchLogPath, encoding: .utf8))?.split(separator: "\n").count ?? 0
    }
    /// The touches after one that reached the app often do too, until VoiceOver starts again.
    private func restartVoiceOver(_ touch: String) throws {
        print("VO TOUCH REACHED THE APP: \(touch)")
        try service.disable()
        try service.enable()
        awaitingFirstSpeech = true
    }
    /// Double taps the button VoiceOver is on. The simulator gives about 1 touch in 15 to the app as well
    /// as to VoiceOver, and VoiceOver's press then opens nothing, because the app still has a finger down
    /// (docs/CI_HISTORY.md, 22 November 2026). Only a double tap that opened nothing and that the app
    /// recorded is made again. Otherwise this returns, and the caller's own wait reports the failure.
    private func activate(_ element: XCUIElement, named label: String, refocused: (String) -> Void = { _ in },
                          opened: () -> Bool) throws {
        for attempt in 1...4 {
            XCTAssertFalse(opened(), "What shows that \(label) opened must not be true before the double tap")
            let leaked = leakedTouches
            element.doubleTap()
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                if opened() { return }
                Thread.sleep(forTimeInterval: 0.25)
            }
            guard leakedTouches > leaked, attempt < 4 else { return }
            try restartVoiceOver("a double tap on \(label)")
            refocused(try touch(element, named: label))
        }
    }
    private func open(_ row: XCUIElement, landingLog: String? = nil, focusLog: String? = nil) throws {
        let label = row.label.components(separatedBy: ",").first ?? row.label
        var activated = try touch(row, named: label)
        print("VO FOCUS open \(label): \(activated)")
        var offset = (landingLog ?? focusLog).map(focusEventCount)
        try activate(row, named: label, refocused: {
            activated = $0
            offset = (landingLog ?? focusLog).map(self.focusEventCount)
        }, opened: {
            if let log = landingLog ?? focusLog, let offset { return self.focusEventCount(log) > offset }
            guard let value = try? self.service.currentSpeech().utterance else { return false }
            return !value.hasPrefix(activated)
        })
        if let landingLog, let offset {
            try assertReaderLanding(landingLog, after: offset, title: label)
            return
        }
        if let focusLog, let offset {
            let deadline = Date().addingTimeInterval(30)
            var latest = "no destination focus event"
            while Date() < deadline {
                let events = focusLogText(focusLog)
                    .split(separator: "\n").dropFirst(offset).map(String.init)
                if let event = events.last { latest = event }
                let stillOnRow = latest.contains("label='\(label),")
                    || (latest.contains("label='\(label)'") && latest.contains("header=false"))
                if !events.isEmpty, !stillOnRow, !latest.contains("label='Reading document…'") {
                    print("VO FOCUS moved from \(label), actual: \(latest)")
                    return
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
            throw NSError(domain: "VoiceOverFocusNotMoved", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Actual focus stayed on \(latest) after opening \(label)"])
        }
        try waitForSpeechToLeave(activated, opening: label)
    }
    /// What an activated control opens can exist before VoiceOver handles the screen change. Until
    /// then speech still names the control, and a traversal started from that phrase skips the
    /// element focus lands on, so wait for the speech to move on before reading what opened.
    @discardableResult
    private func waitForSpeechToLeave(_ activated: String, opening label: String) throws -> String {
        let start = Date(), deadline = start.addingTimeInterval(30)
        var current = activated
        while Date() < deadline {
            // Speech is briefly unavailable while VoiceOver moves focus between screens.
            if let value = try? service.currentSpeech().utterance { current = value }
            if current != activated {
                print("VO FOCUS moved from \(label) after \(String(format: "%.1f", Date().timeIntervalSince(start))) s: \(current)")
                return current
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw NSError(domain: "VoiceOverFocusNotMoved", code: 1, userInfo: [NSLocalizedDescriptionKey: "VoiceOver focus stayed on \(current) after opening \(label)"])
    }
    private func capture(_ name: String, _ app: XCUIApplication) {
        print("VO HIERARCHY \(name)\n\(app.debugDescription)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
    /// Launches the demo with VoiceOver on and opens Weekly review.md from Projects by VoiceOver
    /// alone, asserting the reader's landing. The caller enables VoiceOver.
    private func openWeeklyReview(_ app: XCUIApplication, focusLog: String) throws -> XCUIElement {
        // Launch with VoiceOver already enabled so the initial screen change
        // establishes focus.
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        try focus("Projects", name: "home")
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Latest report")).firstMatch
        try activate(projects, named: "Projects") { report.exists }
        XCTAssertTrue(report.waitForExistence(timeout: 10), app.debugDescription)
        print("VO FOLDER CURRENT: \(try service.currentSpeech().utterance)")
        try focus("Weekly review.md", name: "folder")
        var landingOffset = focusEventCount(focusLog)
        try activate(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Weekly review.md")).firstMatch,
                     named: "Weekly review.md", refocused: { _ in landingOffset = focusEventCount(focusLog) },
                     opened: { app.scrollViews["Rendered Markdown document"].exists })
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 10))
        try assertReaderLanding(focusLog, after: landingOffset, title: "Weekly review.md")
        return report
    }
    /// Document actions has its own journey: see `testDocumentActionsVoiceOverJourney`.
    func testDemoReaderVoiceOverJourney() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]
        let focusLog = recordFocus(of: app)
        try withVoiceOver {
            _ = try openWeeklyReview(app, focusLog: focusLog)
            print("VO MARKDOWN LANDING at=\(Date().timeIntervalSince1970): \(focusLogText(focusLog).split(separator: "\n").last.map(String.init) ?? "none")")
            let read = try speech("MARKDOWN")
            capture("VoiceOver rendered report", app)
            XCTAssertTrue(read.contains { $0.contains("A little closer to home") && $0.contains("Heading") })
            XCTAssertTrue(read.contains { $0.contains("Secure connections") })
            XCTAssertFalse(read.contains { $0.contains("Circle") && $0.contains("Image") }, "Decorative bullets must not be accessibility images")
            XCTAssertFalse(read.contains { $0.localizedCaseInsensitiveContains("double-tap to edit") }, "Read-only content must not advertise editing")
            XCTAssertTrue(read.contains { $0.contains("Area: Connection") && $0.contains("Row 2") }, "Table cells must associate content with their column and row")
            XCTAssertTrue(read.contains { $0.contains("A small configuration") && $0.contains("Heading") }, "Traversal must advance past the table")
            XCTAssertTrue(read.contains { $0.contains("Open Apple documentation") && $0.localizedCaseInsensitiveContains("link") })
            // Inspect the link's speech/trait without opening an external page.
            // A VoiceOver double-tap activates the current focus, irrespective of
            // XCTest's named element. Traversal ended on the external link: move
            // focus back to the intended control before synthesizing activation.
            try focus("Source Button", name: "source", limit: 65, backward: true)
            try activate(app.buttons["Source"], named: "Source") { app.textViews["Bounded source text"].exists }
            XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 5))
            let source = try speech("SOURCE", limit: 12)
            XCTAssertFalse(source.contains { $0.localizedCaseInsensitiveContains("double-tap to edit") })
            try focus("Rendered", name: "rendered", limit: 20, backward: true)
            try activate(app.buttons["Rendered"], named: "Rendered") { !app.textViews["Bounded source text"].exists }
            XCTAssertTrue(app.textViews["Bounded source text"].waitForNonExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.scrollViews["Rendered Markdown document"].exists)
        }
    }
    func testDocumentActionsVoiceOverJourney() throws {
        // On a starved runner the menu can open without XCTest's idle wait ever completing while it
        // stays open: the double tap that opens it and the next one, on Refresh, each wait their full
        // 60 s. The two waits add at most 120 s, and a hosted run that stalled took 239.6 s, so this
        // asks for the lane's 360 s maximum (docs/CI_HISTORY.md, 19 and 20 November 2026).
        executionTimeAllowance = 360
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]
        let focusLog = recordFocus(of: app)
        try withVoiceOver {
            let report = try openWeeklyReview(app, focusLog: focusLog)
            // The menu's button follows the title.
            let button = try focus("Document actions", name: "actions", limit: 12)
            app.buttons["Document actions"].doubleTap()
            // VoiceOver opens the menu after the tap's own wait can end. Reading speech before it
            // has focused the first item starts on the button's phrase and steps past Refresh
            // (docs/CI_HISTORY.md, 20 November 2026).
            // Now and then the double tap chooses Refresh instead: the menu opens over its own button and a
            // second tap lands on the item it puts there, its first. The menu is gone, the document loads
            // again and focus starts over at the Back button (docs/CI_HISTORY.md, 22 November 2026). Seen
            // by where speech went, without a query of the app while a menu may be open. Once the document
            // is back, a touch puts VoiceOver on the button again, and it is then double tapped.
            var opened = try waitForSpeechToLeave(button, opening: "Document actions")
            for attempt in 1...2 where opened.localizedCaseInsensitiveContains("Back button") {
                print("VO DOUBLE TAP CHOSE REFRESH \(attempt): \(opened)")
                XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 30))
                app.buttons["Document actions"].tap()
                opened = try waitForSpeechToLeave(opened, opening: "Document actions")
                guard opened == button else { continue }
                app.buttons["Document actions"].doubleTap()
                opened = try waitForSpeechToLeave(button, opening: "Document actions")
            }
            let actions = try speech("ACTIONS", limit: 12)
            capture("VoiceOver document actions", app)
            XCTAssertTrue(actions.contains { $0.contains("Refresh") && $0.contains("Button") })
            XCTAssertTrue(actions.contains { $0.contains("Disconnect") && $0.contains("Button") })
            try focus("Refresh", name: "refresh", limit: 12, backward: true)
            app.buttons["Refresh"].doubleTap()
            XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 10))
            print("VO REFRESH CURRENT: \(try service.currentSpeech().utterance)")
            try focus("Back Button", name: "back", backward: true)
            try activate(app.navigationBars.buttons["Projects"], named: "Back") { report.exists }
            XCTAssertTrue(report.waitForExistence(timeout: 5))
            print("VO BACK CURRENT: \(try service.currentSpeech().utterance)")
            capture("VoiceOver folder after dismissal", app)
        }
    }
    /// Also runs on iPad: the folder remains beside the detail, so no push can supply focus.
    func testFolderRowReaderLanding() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]
        let focusLog = recordFocus(of: app)
        app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let firstFolderRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Folder")).firstMatch
        XCTAssertTrue(firstFolderRow.waitForExistence(timeout: 30), "Wait for the folder listing before staging its bottom row")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Weekly review.md,")).firstMatch
        let folder = app.descendants(matching: .any).matching(identifier: "workspace-folder").firstMatch
        let scrollSurface = folder.exists ? folder : app
        for _ in 0..<8 {
            if row.exists && row.isHittable { break }
            scrollSurface.swipeUp()
        }
        XCTAssertTrue(row.exists && row.isHittable, app.debugDescription)
        let workspace = app.descendants(matching: .any).matching(identifier: "workspace-reader").firstMatch.exists
        print("VO ROW LAYOUT workspace=\(workspace)")
        try withVoiceOver {
            try open(row, landingLog: focusLog)
            XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
            _ = try speech("ROW MARKDOWN", limit: 8)
            let events = focusLogText(focusLog).split(separator: "\n")
            XCTAssertTrue(events.contains { $0.contains("label='A little closer to home'") && $0.contains("header=true") },
                          "Forward traversal must focus the first content heading; speech can lag it")
            if workspace { XCTAssertTrue(row.exists, "Opening the detail must retain its folder") }
            capture("VoiceOver row reader landing", app)
        }
    }
    func testImageFileRowReaderLanding() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]
        let focusLog = recordFocus(of: app)
        app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let samples = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Search samples, Folder")).firstMatch
        XCTAssertTrue(samples.waitForExistence(timeout: 15)); samples.tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Image sample.png,")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        try withVoiceOver {
            try open(row, landingLog: focusLog)
            _ = try speech("IMAGE FILE", limit: 8)
            let log = focusLogText(focusLog)
            XCTAssertTrue(log.contains("label='Open image Image sample."), "Forward traversal must focus the file's image control")
            capture("VoiceOver image file reader landing", app)
        }
    }
    func testImageViewerFailureRetryShareAndReturn() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--voiceover-image-fixture"]
        try withVoiceOver {
            // Keep VoiceOver enabled through launch, then explicitly focus the
            // asynchronously loaded image before querying speech, as for JSON/SVG.
            app.launch()
            XCTAssertTrue(app.buttons["Open image diagram.png"].waitForExistence(timeout: 10))
            try open(app.buttons["Open image diagram.png"])
            XCTAssertTrue(app.buttons["Tap to retry"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["Share"].isEnabled)
            let errors = try speech("IMAGE ERROR", limit: 15)
            capture("VoiceOver image error", app)
            XCTAssertTrue(errors.contains { $0.contains("Local image fixture unavailable") })
            XCTAssertTrue(errors.contains { $0.contains("Tap to retry") && $0.contains("Button") })
            // VoiceOver supplies traversal/speech; XCTest activates the named control.
            for _ in 0..<8 { _ = try service.moveBackward() }
            try focus("Tap to retry Button", name: "retry")
            try activate(app.buttons["Tap to retry"], named: "Tap to retry") { app.buttons["Share"].isEnabled }
            XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 5))
            let deadline = Date().addingTimeInterval(8)
            while !app.buttons["Share"].isEnabled && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
            XCTAssertTrue(app.buttons["Share"].isEnabled)
            let image = try speech("IMAGE LOADED", limit: 15)
            capture("VoiceOver image loaded", app)
            XCTAssertTrue(image.contains { $0.localizedCaseInsensitiveContains("purple") },
                          "Full-screen traversal should expose the image's alt description")
            for _ in 0..<8 { _ = try service.moveBackward() }
            try focus("Share", name: "share")
            try activate(app.buttons["Share"], named: "Share") { app.buttons["Close"].exists }
            XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 10), app.debugDescription)
            _ = try speech("SHARE", limit: 10)
            capture("VoiceOver share sheet", app)
            try focus("Close", name: "close-share", limit: 20, backward: true)
            try activate(app.buttons["Close"], named: "Close") { !app.buttons["Close"].exists }
            XCTAssertTrue(app.buttons["Close"].waitForNonExistence(timeout: 10))
            try focus("Done Button", name: "done-image", limit: 20, backward: true)
            try activate(app.buttons["Done"], named: "Done") { !app.buttons["Done"].exists }
            XCTAssertTrue(app.buttons["Done"].waitForNonExistence(timeout: 5))
            let returned = try service.currentSpeech().utterance
            print("VO IMAGE RETURN CURRENT: \(returned)")
            capture("VoiceOver image focus return", app)
            XCTAssertTrue(returned.contains("Open image diagram.png"), "Dismissal should return VoiceOver to its invoking image")
        }
    }
    func testTableCellLinkAndFollowingLinkRemainAccessible() throws {
        let app = XCUIApplication.underTest()
        app.launchArguments = ["--voiceover-table-links-fixture"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Local Markdown heading"].waitForExistence(timeout: 10))
        try withVoiceOver {
            let read = try speech("TABLE LINKS", limit: 20)
            capture("VoiceOver table and following links", app)
            XCTAssertTrue(read.contains { $0.contains("Reference: Local cell link") && $0.contains("Row 2") })
            XCTAssertTrue(read.contains { $0.contains("Local cell link") && $0.contains("Link") },
                          "A cell description must preserve the link trait")
            XCTAssertTrue(read.contains { $0.contains("After table link") && $0.contains("Link") })
        }
    }
    func testFocusStartsAtTheTopOfADocumentThatLoadsSlowly() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--voiceover-slow-reader-fixture"]
        let focusLog = recordFocus(of: app)
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Long lines.json")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        try withVoiceOver {
            try open(row, focusLog: focusLog)
            XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 15))
            waitForFocusToSettle(focusLog)
            let utterances = try speech("SLOW JSON", limit: 10)
            capture("VoiceOver document after slow load", app)
            XCTAssertTrue(utterances.contains { $0.contains("Local preview sample") })
            assertFocusReadTheStartOfLongJSON(focusLog)
        }
    }
    func testCachedRefreshingAndFailureSpeech() throws {
        let app = XCUIApplication.underTest()
        app.launchArguments = ["--voiceover-stale-fixture", "--voiceover-delayed-fixture"]
        _ = recordFocus(of: app)
        try withVoiceOver {
            app.launch()
            XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 10))
            let refreshing = try speech("REFRESHING", limit: 7)
            capture("VoiceOver cached reader refreshing", app)
            XCTAssertTrue(refreshing.contains { $0.contains("Updating") })
            let banner = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Too Large to Preview")).firstMatch
            XCTAssertTrue(banner.waitForExistence(timeout: 18))
            // VoiceOver can step past a document whose banner has only just replaced "Updating…", and read
            // it on another pass (docs/CI_HISTORY.md, 22 November 2026). The banner must be read by the third.
            var failed: [String] = []
            for pass in 1...3 {
                for _ in 0..<8 { _ = try service.moveBackward() }
                failed = try speech("REFRESH FAILED", limit: 9)
                if failed.contains(where: { $0.contains("Previously loaded") || $0.contains("Cached local report") }) { break }
                if failed.contains("Too Large to Preview"), !app.scrollViews["Rendered Markdown document"].exists {
                    capture("VoiceOver cached refresh replaced the document", app)
                    XCTFail("Refresh replaced the cached copy with the full preview refusal: \(failed)")
                    return
                }
                print("VO STEPPED PAST THE DOCUMENT \(pass): \(failed)")
                if pass < 3 { sleep(3) }
            }
            capture("VoiceOver cached refresh failed", app)
            XCTAssertTrue(failed.contains { $0.contains("Previously loaded copy") && $0.contains("Too Large") },
                          "Expected the cached-copy failure banner in speech: \(failed)")
        }
    }
    func testRecentRemovalVoiceOverActionDiscoveryAndSwipeControlKeepHomeAccessible() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--small-features-fixture", "--feature-case=vo-recents"]; app.launch()
        let recent = app.buttons["recent-F3000000-0000-0000-0000-000000000001"]
        XCTAssertTrue(recent.waitForExistence(timeout: 15))
        try withVoiceOver {
            try focus("Weekly review.md", name: "recent entry", limit: 35)
            let current = try service.currentSpeech().utterance
            XCTAssertTrue(current.localizedCaseInsensitiveContains("actions"), "Recent row must offer accessibility actions")
            app.swipeUp()
            let action = try service.currentSpeech().utterance
            print("VO RECENT ACTION: \(action)")
            XCTAssertTrue(action.localizedCaseInsensitiveContains("Remove from Recents"))
            capture("VoiceOver recent removal action discovery", app)
        }
        // XCTest's touch synthesis does not reliably invoke a selected VoiceOver
        // custom action. Exercise the native swipe control in touch mode, then
        // restore VoiceOver for the post-removal Home/focus checks.
        let start = recent.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        let end = recent.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
        let remove = app.buttons["Remove from Recents"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        remove.tap()
        XCTAssertTrue(app.navigationBars["RemoteFiles"].waitForExistence(timeout: 5), "The removal action must keep Home visible")
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["RemoteFiles"].waitForExistence(timeout: 10))
        XCTAssertFalse(recent.exists, "Removal must persist across relaunch")
        try withVoiceOver {
            try focus("Projects", name: "Home after recent removal relaunch", limit: 35)
            capture("VoiceOver recent removal", app)
        }
    }
    func testNestedDisconnectVoiceOverReturnsFocusToHome() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--small-features-fixture", "--feature-case=vo-disconnect", "--feature-slow-read"]; app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 15))
        try withVoiceOver {
            try focus("Projects", name: "fixture Home", limit: 35)
            let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Fixture Mac")).firstMatch
            let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports,")).firstMatch
            try activate(projects, named: "Projects") { reports.exists }
            XCTAssertTrue(reports.waitForExistence(timeout: 10)); try focus("Reports, Folder", name: "nested folder", limit: 35)
            try activate(reports, named: "Reports") { app.navigationBars["Reports"].exists }
            XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.buttons["Folder actions"].waitForExistence(timeout: 10))
            app.buttons["Folder actions"].doubleTap()
            XCTAssertTrue(app.buttons["Disconnect"].waitForExistence(timeout: 5)); try focus("Disconnect", name: "folder menu", limit: 15)
            app.buttons["Disconnect"].doubleTap()
            XCTAssertTrue(app.navigationBars["RemoteFiles"].waitForExistence(timeout: 10))
            try focus("Projects", name: "Home after disconnect", limit: 35)
            XCTAssertFalse(app.navigationBars.buttons["Projects"].exists)
            capture("VoiceOver nested Disconnect", app)
        }
    }
    func testFolderResultsShowMoreAndRetryFailedOnce() throws { checkFolderResults(at: []) }
    func testFolderResultsStayReachableAtTheLargestTextSize() throws {
        checkFolderResults(at: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }
    /// The fixture's folder and first file have 255-byte names, and it refuses a second Retry Failed.
    private func checkFolderResults(at textSize: [String]) {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--folder-results-fixture"] + textSize; app.launch()
        func tap(_ button: XCUIElement) {
            for _ in 0..<100 { if button.exists && button.isHittable { break }; app.swipeUp(velocity: .fast) }
            XCTAssertTrue(button.exists && button.isHittable, app.debugDescription)
            button.tap()
        }
        let row = app.buttons["folder-transfer-results"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), app.debugDescription)
        for name in ["Remove", "Retry Failed"] {
            let button = app.buttons[name].firstMatch
            for _ in 0..<8 { if button.exists && button.isHittable { break }; app.swipeUp() }
            XCTAssertTrue(button.exists && button.isHittable, "\(name) must be reachable from the row. " + app.debugDescription)
        }
        for _ in 0..<8 { if row.isHittable { break }; app.swipeDown() }
        row.tap()
        XCTAssertTrue(app.navigationBars["Transfer Results"].waitForExistence(timeout: 10), app.debugDescription)
        capture("Folder results", app)
        tap(app.buttons["folder-group-failed"])
        let group = app.navigationBars["Failed"]
        XCTAssertTrue(group.waitForExistence(timeout: 10), app.debugDescription)
        let first = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "-finish.md")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10), "The whole name must be readable. " + app.debugDescription)
        capture("Folder results, failed files", app)
        let more = app.buttons["folder-results-more"]
        tap(more)
        XCTAssertTrue(more.waitForNonExistence(timeout: 10), "All 150 files must be listed")
        group.buttons.firstMatch.tap()
        XCTAssertTrue(group.waitForNonExistence(timeout: 10))
        // The transfers list beneath the results has the same buttons.
        let results = app.collectionViews["folder-results"], retry = results.buttons["Retry Failed"]
        for _ in 0..<8 { if retry.exists && retry.isHittable { break }; app.swipeDown() }
        tap(retry)
        let status = results.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Downloading")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(retry.waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists, "Retry Failed must start the transfer once")
        capture("Folder results after Retry Failed", app)
        app.navigationBars["Transfer Results"].buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Transfer Results"].waitForNonExistence(timeout: 10))
    }
    func testPublicKeyConfirmationVoiceOverAccountKeyCancelAndResult() throws {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--small-features-fixture", "--feature-case=vo-key-install"]; app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 15))
        // Staged in touch mode; setUp turns off any VoiceOver a killed method left on, under which these
        // taps would only move focus (docs/CI_HISTORY.md, 17 November 2026).
        app.buttons["Settings"].tap()
        let keys = app.buttons["SSH Keys"]
        XCTAssertTrue(keys.waitForExistence(timeout: 15), app.debugDescription); keys.tap()
        let identity = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixture Public Identity")).firstMatch
        XCTAssertTrue(identity.waitForExistence(timeout: 10)); identity.tap()
        let install = app.buttons["Install Public Key on Server"]
        XCTAssertTrue(install.waitForExistence(timeout: 10)); if !install.isHittable { app.swipeUp() }; install.tap()
        let password = app.secureTextFields["Account password"]
        XCTAssertTrue(password.waitForExistence(timeout: 10)); password.tap(); password.typeText("public-fixture-password")
        let review = app.buttons["Review Installation"]
        for _ in 0..<5 {
            if review.exists && review.isHittable { break }
            // On a small screen the keyboard covers the start of app.swipeUp(),
            // so that gesture reaches the keyboard instead of scrolling the form.
            let top = app.navigationBars["Install Public Key"].frame.maxY + 12
            let keyboard = app.keyboards.firstMatch
            let bottom = (keyboard.exists ? keyboard.frame.minY : app.frame.maxY) - 20
            XCTAssertGreaterThan(bottom - top, 80, "The installation form must expose a scrollable area")
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = app.frame.midX
            origin.withOffset(CGVector(dx: x, dy: top + (bottom - top) * 0.85))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x, dy: top + (bottom - top) * 0.15)))
        }
        XCTAssertTrue(review.exists && review.isHittable, app.debugDescription); review.tap()
        XCTAssertTrue(app.navigationBars["Confirm Installation"].waitForExistence(timeout: 5))
        try withVoiceOver {
            try focus("fixture@fixture.invalid:22", name: "confirmation account", limit: 25)
            let details = try speech("PUBLIC KEY CONFIRMATION", limit: 16)
            XCTAssertTrue(details.contains { $0.contains("Fixture Public Identity") })
            XCTAssertTrue(details.contains { $0.contains("SHA256:") })
            XCTAssertTrue(details.contains { $0.contains("ssh-ed25519") })
            try focus("Cancel", name: "cancel confirmation", limit: 35, backward: true)
            try activate(app.navigationBars["Confirm Installation"].buttons["Cancel"], named: "Cancel") { !app.navigationBars["Confirm Installation"].exists }
            XCTAssertTrue(app.navigationBars["Confirm Installation"].waitForNonExistence(timeout: 5))
            try focus("Review Installation", name: "review again", limit: 35)
            try activate(app.buttons["Review Installation"], named: "Review Installation") { app.navigationBars["Confirm Installation"].exists }
            XCTAssertTrue(app.navigationBars["Confirm Installation"].waitForExistence(timeout: 5))
            try focus("Install Public Key", name: "confirm public key", limit: 35)
            let result = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Public key installed for fixture@fixture.invalid:22")).firstMatch
            try activate(app.buttons["Install Public Key"], named: "Install Public Key") { result.exists }
            XCTAssertTrue(result.waitForExistence(timeout: 10))
            try focus("Public key installed", name: "installation result", limit: 35)
            capture("VoiceOver public-key installation result", app)
        }
    }

}
