import XCTest
import UIKit
import CryptoKit
import Security
import NIOSSH
@testable import RemoteFilesCore

extension XCUIElement {
    /// Waits briefly for the element to become selected.
    func waitForSelection(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if exists && isSelected { return true }; usleep(200_000) }
        return exists && isSelected
    }
}

extension XCUIApplication {
    /// The app under test, without Xcode's console mirroring of unified logs.
    ///
    /// XCTest answers each accessibility query on the app's main thread and logs every
    /// attribute it fetches (about 9 MB per journey). With `OS_ACTIVITY_DT_MODE` set, those
    /// messages are also written synchronously to the app's stderr, a pseudo-terminal that
    /// xcodebuild drains through its own main thread. On a loaded CI runner xcodebuild runs at
    /// utility priority and stops draining, so the app blocks in `writev` while serving the
    /// query and XCTest reports snapshot timeouts. The messages still reach the unified log.
    static func underTest() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["OS_ACTIVITY_DT_MODE"] = "NO"
        return app
    }

    /// The connection form keeps its port and jump-host options under Advanced.
    func expandAdvancedConnectionOptions() {
        let advanced = buttons["Advanced"]
        for _ in 0..<4 { if advanced.exists && advanced.isHittable { break }; swipeUp() }
        XCTAssertTrue(advanced.exists && advanced.isHittable, debugDescription)
        advanced.tap()
    }

    /// Opens Find with ⌘F and returns whether `query`, its field, appeared.
    ///
    /// SpringBoard registers ⌘F too, and takes it until UIKit has registered the app's shortcuts.
    /// That follows one of the first chords after launch, not always the first, and a ⌘F sent
    /// before it does nothing. With Find open ⌘F only focuses its field, so the chord is repeated
    /// until Find opens, and each loss is logged. See "A ⌘F taken by SpringBoard" in
    /// docs/CI_HISTORY.md.
    @discardableResult func openFindWithShortcut(expecting query: XCUIElement) -> Bool {
        for press in 1...3 {
            typeKey("f", modifierFlags: .command)
            if query.waitForExistence(timeout: 10) { return true }
            print("UI SHORTCUT ⌘F did not open Find on press \(press)")
        }
        return false
    }
}

@MainActor
final class RemoteFilesUITests: XCTestCase {
    func testOfflineFolderSnapshotBrowsesSubfoldersAfterDisconnectBackgroundAndRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports,")).firstMatch
        revealFolderRow(reports, in: app).tap()
        app.buttons["Folder actions"].tap()
        if app.buttons["Remove Offline Folder"].exists {
            app.buttons["Remove Offline Folder"].tap()
            app.buttons["Folder actions"].tap()
        }
        // Saving starts straight away, following the folder's Show Hidden Files setting.
        XCTAssertTrue(app.buttons["Keep Folder Offline"].waitForExistence(timeout: 5)); app.buttons["Keep Folder Offline"].tap()
        let saved = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.otherElements["offline-save-progress"])
        wait(for: [saved], timeout: 15)
        app.buttons["Folder actions"].tap()
        XCTAssertTrue(app.buttons["Update Offline Folder"].waitForExistence(timeout: 5))
        app.buttons["Disconnect"].tap()
        let library = app.buttons["offline-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10)); library.tap()
        let folder = app.buttons["offline-folder-Reports"]
        XCTAssertTrue(folder.waitForExistence(timeout: 10)); folder.tap()
        XCTAssertTrue(app.staticTexts["offline-folder-date"].waitForExistence(timeout: 5))
        let nested = app.buttons["offline-subfolder-2026"]
        XCTAssertTrue(nested.waitForExistence(timeout: 5)); nested.tap()
        let file = app.buttons["offline-file-Quarterly review.md"]
        XCTAssertTrue(file.waitForExistence(timeout: 5)); file.tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        // The Markdown scroll container appears while its document is still preparing.
        // Wait for the leased reader's toolbar, rather than accepting that placeholder.
        XCTAssertTrue(app.buttons["Share Original"].waitForExistence(timeout: 15))
        attachScreenshot("Saved folder nested Markdown reader")
        XCUIDevice.shared.press(.home)
        waitForBackground(app); app.activate()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        app.terminate(); app.launch()
        XCTAssertTrue(library.waitForExistence(timeout: 15)); library.tap()
        XCTAssertTrue(folder.waitForExistence(timeout: 10)); folder.tap()
        attachScreenshot("Offline folder snapshot and subfolders")
        XCTAssertTrue(nested.waitForExistence(timeout: 5)); nested.tap()
        XCTAssertTrue(file.waitForExistence(timeout: 5)); file.tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        app.navigationBars.buttons["2026"].tap()
        app.navigationBars.buttons["Reports"].tap()
        let linked = app.buttons["offline-file-Linked notes.md"]
        XCTAssertTrue(linked.waitForExistence(timeout: 5)); linked.tap()
        let scroll = app.scrollViews["Rendered Markdown document"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 15))
        try revealDocumentLink("Jump to note heading", in: app, scroll: scroll).tap()
        XCTAssertTrue(app.staticTexts["Linked note marker"].isHittable)
        try revealDocumentLink("Open heading details", in: app, scroll: scroll).tap()
        XCTAssertTrue(app.navigationBars["Heading notes.md"].waitForExistence(timeout: 10))
        let details = app.staticTexts["Heading navigation reached the linked details section."]
        XCTAssertTrue(details.waitForExistence(timeout: 10) && details.isHittable)
        attachScreenshot("Offline document link to a saved heading")
        app.navigationBars.buttons["Linked notes.md"].tap()
        XCTAssertTrue(documentLink("Open heading details", in: scroll).waitForExistence(timeout: 10))
        XCTAssertTrue(documentLink("Open heading details", in: scroll).isHittable, "Back restores the saved reader position")
        for (label, explanation) in [("Missing note", "isn’t saved here"), ("Open parent guide", "leaves the saved folder")] {
            try revealDocumentLink(label, in: app, scroll: scroll).tap()
            let alert = app.alerts["Couldn’t open link"]
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", explanation)).firstMatch.exists)
            alert.buttons["OK"].tap()
            XCTAssertTrue(app.navigationBars["Linked notes.md"].exists)
        }
        try revealDocumentLink("Open nested review", in: app, scroll: scroll).tap()
        XCTAssertTrue(app.navigationBars["Quarterly review.md"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["offline-copy-date"].exists)
        app.navigationBars.buttons["Linked notes.md"].tap()
        app.navigationBars.buttons["Reports"].tap()
        app.buttons["Saved folder actions"].tap(); app.buttons["Remove Offline Folder"].tap()
        // The removed snapshot stops presenting rows, while the live demo original stays intact.
        XCTAssertTrue(app.staticTexts["Saved folder unavailable"].waitForExistence(timeout: 5))
    }

    private func openDemoOfflineNavigationGuide() -> XCUIApplication {
        continueAfterFailure = false
        let app = launchDemoReader(filename: "Navigation guide.md")
        app.buttons["Document actions"].tap()
        if app.buttons["Remove Offline Copy"].exists {
            app.buttons["Remove Offline Copy"].tap()
            app.buttons["Document actions"].tap()
        }
        XCTAssertTrue(app.buttons["Keep Offline"].waitForExistence(timeout: 5))
        app.buttons["Keep Offline"].tap()
        // Disconnect uses the production cancel/drain path. Wait for commit before doing so.
        let saved = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.otherElements["offline-save-progress"])
        wait(for: [saved], timeout: 15)
        app.buttons["Document actions"].tap()
        XCTAssertTrue(app.buttons["Update Offline Copy"].waitForExistence(timeout: 5))
        app.buttons["Disconnect"].tap()
        let library = app.buttons["offline-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10)); library.tap()
        let file = app.buttons["offline-file-Navigation guide.md"]
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        attachScreenshot("Offline library with saved file")
        file.tap()
        XCTAssertTrue(app.staticTexts["offline-copy-date"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Share Original"].exists)
        attachScreenshot("Offline Markdown copy after disconnect")
        return app
    }

    func testOfflineShareOriginalPresentsAndCancels() {
        let app = openDemoOfflineNavigationGuide()
        for _ in 0..<2 {
            app.buttons["Share Original"].tap()
            let popup = app.popovers.firstMatch
            XCTAssertTrue(popup.waitForExistence(timeout: 15), app.debugDescription)
            // A separate system process fills the sheet's activity list; it can start slowly on loaded runners.
            XCTAssertTrue(popup.cells["Save to Files"].waitForExistence(timeout: 30), app.debugDescription)
            let dismiss = app.otherElements["PopoverDismissRegion"].firstMatch
            XCTAssertTrue(dismiss.exists)
            attachScreenshot("Offline original native share sheet")
            dismiss.tap()
            XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.scrollViews["Rendered Markdown document"].firstMatch.waitForExistence(timeout: 15))
        }
    }

    func testOfflineCopyHeadingAndMissingDocumentLinks() throws {
        let app = openDemoOfflineNavigationGuide()
        let reader = app.scrollViews["Rendered Markdown document"].firstMatch
        try revealDocumentLink("Jump to marker 20", in: app, scroll: reader).tap()
        XCTAssertTrue(reader.staticTexts["Reading marker 20"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(reader.staticTexts["Reading marker 20"].firstMatch.isHittable)
        try revealDocumentLink("Open nested note", in: app, scroll: reader).tap()
        let missing = app.alerts["Couldn’t open link"]
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        XCTAssertTrue(missing.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "isn’t saved here")).firstMatch.exists)
        missing.buttons["OK"].tap()
    }

    func testOfflineCopyFindsTextAndListsHeadings() throws {
        let app = openDemoOfflineNavigationGuide()
        let reader = app.scrollViews["Rendered Markdown document"].firstMatch
        // The document fills the reader: an empty notice above it once took half the height,
        // leaving a blank band under the title (iPad, 18 November 2026).
        let title = app.navigationBars.containing(.staticText, identifier: "offline-copy-date").firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 10) && title.exists)
        XCTAssertLessThan(reader.frame.minY - title.frame.maxY, 80, "The saved copy starts below its title, not partway down")
        let find = app.buttons["Find in Document"]
        XCTAssertTrue(find.waitForExistence(timeout: 5)); find.tap()
        let query = app.textFields["reader-find-query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5)); query.tap(); query.typeText("Reading marker 26")
        let status = app.staticTexts["reader-find-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        wait(for: [expectation(for: NSPredicate(format: "label == %@", "1 of 1"), evaluatedWith: status)], timeout: 10)
        app.buttons["Next result"].tap() // Dismiss keyboard and reveal the active match.
        XCTAssertTrue(reader.staticTexts["Reading marker 26"].firstMatch.isHittable, app.debugDescription)
        attachScreenshot("Find in an offline copy")
        app.buttons["Done"].tap()
        XCTAssertFalse(query.exists)

        let headings = app.buttons["Headings"]
        XCTAssertTrue(headings.waitForExistence(timeout: 5)); headings.tap()
        // The Offline Files list stays behind the sheet; scroll the headings list itself.
        let outline = app.collectionViews.containing(NSPredicate(format: "label ENDSWITH %@", ", heading level 2")).firstMatch
        XCTAssertTrue(outline.waitForExistence(timeout: 5))
        let last = outline.buttons["Navigation return marker, heading level 2"]
        for _ in 0..<10 { if last.exists && last.isHittable { break }; outline.swipeUp() }
        XCTAssertTrue(last.waitForExistence(timeout: 5) && last.isHittable, app.debugDescription)
        attachScreenshot("Headings in an offline copy")
        last.tap()
        let marker = reader.staticTexts["Navigation return marker"].firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 10) && marker.isHittable, app.debugDescription)
        XCTAssertTrue(app.staticTexts["offline-copy-date"].exists, "Headings stay in the offline reader")
    }

    /// Nothing published inside the Offline Files sheet reaches the scene's commands, so its
    /// keys are key commands on the sheet. XCTest sends ⌘ combinations as real key commands,
    /// unlike Escape and Return.
    ///
    /// Each `typeKey` attaches a new virtual keyboard and sends its keys at once. Until a keyboard
    /// has been attached, UIKit hasn't registered the app's shortcuts with the system, so the first
    /// chord goes to whichever process in the keyboard-focus chain registered it: SpringBoard
    /// registers ⌘F, ⌘G and ⇧⌘G and drops them, and other chords fall through to the app. The first
    /// shortcut here is therefore ⌥⌘U, and the test checks that it acts.
    func testReaderShortcutsDriveAnOfflineCopy() throws {
        let app = openDemoOfflineNavigationGuide()
        // ⌥⌘U switches between Rendered and Source, from the first key after launch.
        let rendered = app.scrollViews["Rendered Markdown document"].firstMatch
        let source = app.textViews["Bounded source text"].firstMatch
        app.typeKey("u", modifierFlags: [.command, .option])
        XCTAssertTrue(source.waitForExistence(timeout: 20), "The first shortcut after launch, ⌥⌘U, shows the source of an offline copy")
        app.typeKey("u", modifierFlags: [.command, .option])
        XCTAssertTrue(rendered.waitForExistence(timeout: 20), "⌥⌘U shows the rendered offline copy again")

        // ⌘F finds; ⌘G and ⇧⌘G move between results.
        let query = app.textFields["reader-find-query"]
        XCTAssertTrue(app.openFindWithShortcut(expecting: query), "⌘F opens Find in an offline copy")
        wait(for: [expectation(for: NSPredicate(format: "hasKeyboardFocus == true"), evaluatedWith: query)], timeout: 20)
        query.typeText("Reading marker 2")
        let status = app.staticTexts["reader-find-status"]
        func expectStatus(_ label: String) {
            wait(for: [expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: status)], timeout: 30)
        }
        expectStatus("1 of 10")
        app.typeKey("g", modifierFlags: .command); expectStatus("2 of 10")
        app.typeKey("g", modifierFlags: [.command, .shift]); expectStatus("1 of 10")
        attachScreenshot("Find in an offline copy driven from the keyboard")
        app.buttons["Done"].tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: query)], timeout: 20)
        // Closing Find publishes the reader's commands again, so ⌘F reopens it.
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(query.waitForExistence(timeout: 20), "⌘F reopens Find after Done")
        app.buttons["Done"].tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: query)], timeout: 20)

        // ⇧⌘J lists headings.
        app.typeKey("j", modifierFlags: [.command, .shift])
        let headings = app.navigationBars["Headings"]
        XCTAssertTrue(headings.waitForExistence(timeout: 20), "⇧⌘J lists headings in an offline copy")
        // Menu commands now observe the offline reader too; a covering sheet must still
        // keep the underlying reader from responding to its source shortcut.
        app.typeKey("u", modifierFlags: [.command, .option])
        headings.buttons["Done"].tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: headings)], timeout: 20)
        XCTAssertTrue(app.staticTexts["offline-copy-date"].exists, "The shortcuts stay in the offline reader")
        XCTAssertTrue(rendered.exists, "Source stays unchanged while Headings covers the reader")

        // ⌘[ returns to the library, where the reader's commands are gone with it.
        app.typeKey("[", modifierFlags: .command)
        let file = app.buttons["offline-file-Navigation guide.md"]
        XCTAssertTrue(file.waitForExistence(timeout: 20), "⌘[ goes back in Offline Files")
        app.typeKey("f", modifierFlags: .command)
        XCTAssertFalse(query.waitForExistence(timeout: 3), "⌘F does nothing once the reader is closed")
        XCTAssertTrue(file.exists)
    }

    func testOfflineImageOpensZoomViewerAndReturnsToTheReader() throws {
        continueAfterFailure = false
        let app = launchDemoSearchSamples()
        let image = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Image sample.png,")).firstMatch
        revealFolderRow(image, in: app).press(forDuration: 1)
        if app.buttons["Remove Offline Copy"].exists {
            app.buttons["Remove Offline Copy"].tap()
            image.press(forDuration: 1)
        }
        XCTAssertTrue(app.buttons["Keep Offline"].waitForExistence(timeout: 5)); app.buttons["Keep Offline"].tap()
        let saved = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.otherElements["offline-save-progress"])
        wait(for: [saved], timeout: 15)
        app.buttons["Folder actions"].tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5)); disconnect.tap()
        let library = app.buttons["offline-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10)); library.tap()
        let file = app.buttons["offline-file-Image sample.png"]
        XCTAssertTrue(file.waitForExistence(timeout: 10)); file.tap()
        XCTAssertTrue(app.staticTexts["offline-copy-date"].waitForExistence(timeout: 10))
        let open = app.buttons["Open image Image sample.png full screen"]
        XCTAssertTrue(open.waitForExistence(timeout: 15), app.debugDescription)
        for _ in 0..<2 {
            open.tap()
            let viewer = app.navigationBars["Image sample.png"]
            XCTAssertTrue(viewer.buttons["Done"].waitForExistence(timeout: 10), app.debugDescription)
            let zoomable = app.images["Image sample.png"]
            XCTAssertTrue(zoomable.waitForExistence(timeout: 10), app.debugDescription)
            // The reader's copy shows at once; Share waits for the full-size decode.
            let shareable = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: viewer.buttons["Share"])
            wait(for: [shareable], timeout: 15)
            zoomable.pinch(withScale: 3, velocity: 3)
            attachScreenshot("Offline image zoom viewer")
            viewer.buttons["Done"].tap()
            // Returning keeps the reader's preview and lease rather than reopening the copy.
            XCTAssertTrue(open.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.staticTexts["offline-copy-date"].exists)
        }
        app.navigationBars.buttons["Offline Files"].tap()
        XCTAssertTrue(file.waitForExistence(timeout: 5)); file.press(forDuration: 1)
        app.buttons["Remove Offline Copy"].tap()
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
    }

    func testOfflineSearchShowsNoMatchesAndOffersActionsOnAResult() {
        let app = openDemoOfflineNavigationGuide()
        app.navigationBars.buttons["Offline Files"].tap()
        let file = app.buttons["offline-file-Navigation guide.md"]
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.tap(); field.typeText("unlikelymissingname")
        let empty = app.descendants(matching: .any)["offline-no-matches"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(file.exists)
        field.buttons["Clear text"].tap()
        field.typeText("guide")
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Update Offline Copy"].waitForExistence(timeout: 5))
        app.buttons["Remove Offline Copy"].tap()
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
    }

    func testQuickOpenOfflineResultKeepsItsReaderAfterBackgrounding() throws {
        let app = openDemoOfflineNavigationGuide()
        let file = app.buttons["offline-file-Navigation guide.md"]
        app.navigationBars.buttons["Offline Files"].tap()
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["offline-library"].waitForExistence(timeout: 5))
        app.typeKey("p", modifierFlags: .command)
        let field = app.textFields["File name or absolute path"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(); field.typeText("guide")
        let hit = app.buttons.matching(identifier: "quick-open-result")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Navigation guide.md", "Offline")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 5), app.debugDescription)
        hit.tap()
        XCTAssertTrue(app.staticTexts["offline-copy-date"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].firstMatch.waitForExistence(timeout: 15))
        XCUIDevice.shared.press(.home)
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(app.staticTexts["offline-copy-date"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].firstMatch.waitForExistence(timeout: 15))
        app.navigationBars.buttons["Offline Files"].tap()
        XCTAssertTrue(file.waitForExistence(timeout: 5)); file.press(forDuration: 1)
        app.buttons["Remove Offline Copy"].tap()
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
    }

    func testOfflineCopyOpensAfterDisconnectAndRelaunchAndCanBeRemoved() throws {
        let app = openDemoOfflineNavigationGuide()
        let library = app.buttons["offline-library"]
        let file = app.buttons["offline-file-Navigation guide.md"]
        XCUIDevice.shared.press(.home)
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(app.staticTexts["offline-copy-date"].waitForExistence(timeout: 10), "Return to the same offline reader")
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].firstMatch.waitForExistence(timeout: 15), "Reopen protected local bytes on activation")
        XCTAssertTrue(app.buttons["Share Original"].exists)

        app.terminate(); app.launch()
        XCTAssertTrue(library.waitForExistence(timeout: 15)); library.tap()
        XCTAssertTrue(file.waitForExistence(timeout: 10)); file.tap()
        // The first read of the saved copy in a fresh process has no app deadline; give it a cold-start bound.
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].firstMatch.waitForExistence(timeout: 60), app.debugDescription)
        app.navigationBars.buttons["Offline Files"].tap()
        XCTAssertTrue(file.waitForExistence(timeout: 5)); file.press(forDuration: 1)
        app.buttons["Remove Offline Copy"].tap()
        XCTAssertTrue(app.staticTexts["No offline files"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Done"].tap()
        // Removing a local copy must leave the remote demo original readable.
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 10)); projects.tap()
        let original = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Navigation guide.md,")).firstMatch
        revealFolderRow(original, in: app).tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].firstMatch.waitForExistence(timeout: 15))
    }

    func testOfflineAudioPinnedFromFolderKeepsLocalPlaybackControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let audio = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sample audio.m4a,")).firstMatch
        revealFolderRow(audio, in: app).press(forDuration: 1)
        if app.buttons["Remove Offline Copy"].exists {
            app.buttons["Remove Offline Copy"].tap()
            audio.press(forDuration: 1)
        }
        XCTAssertTrue(app.buttons["Keep Offline"].waitForExistence(timeout: 5)); app.buttons["Keep Offline"].tap()
        let saved = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.otherElements["offline-save-progress"])
        wait(for: [saved], timeout: 15)
        audio.tap()
        XCTAssertTrue(app.sliders["Playback position"].waitForExistence(timeout: 20))
        app.buttons["Document actions"].tap()
        XCTAssertTrue(app.buttons["Update Offline Copy"].waitForExistence(timeout: 5))
        app.buttons["Disconnect"].tap()
        let library = app.buttons["offline-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10)); library.tap()
        let file = app.buttons["offline-file-Sample audio.m4a"]
        XCTAssertTrue(file.waitForExistence(timeout: 10)); file.tap()
        XCTAssertTrue(app.staticTexts["offline-copy-date"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.sliders["Playback position"].waitForExistence(timeout: 20), app.debugDescription)
        app.buttons["Play"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5)); app.buttons["Pause"].tap()
        attachScreenshot("Offline local audio playback")
        app.navigationBars.buttons["Offline Files"].tap()
        XCTAssertTrue(file.waitForExistence(timeout: 5)); file.press(forDuration: 1)
        app.buttons["Remove Offline Copy"].tap()
    }

    func testAdaptiveWorkspaceKeepsLibraryFolderAndReaderOnIPad() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { if isPad { XCUIDevice.shared.orientation = .portrait } }
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        // With no folder chosen the library opens itself, even where it has to overlay.
        waitUntilHittable(projects); projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        // Layout follows size classes, so an unfolded iPhone Duo shows the workspace too.
        let usesWorkspace = app.staticTexts["Choose a file"].waitForExistence(timeout: 2)
        if isPad { XCTAssertTrue(usesWorkspace, "A landscape iPad shows the split workspace") }
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Latest report")).firstMatch
        // An iPad window tiles all three columns; an unfolded iPhone Duo overlays the library,
        // which closes once it has opened the folder.
        if usesWorkspace && isPad { XCTAssertTrue(projects.isHittable, "A tiled library stays open") }
        if usesWorkspace && !isPad {
            let closed = expectation(for: NSPredicate(format: "hittable == false"), evaluatedWith: projects)
            closed.expectationDescription = "An overlaid library closes once it opens a folder"
            wait(for: [closed], timeout: 10)
        }
        // Centre the row before opening it so the hit test below checks whether the
        // folder column is still visible alongside the reader.
        revealFolderRow(report, in: app, keepingNearCentre: usesWorkspace && isPad).tap()
        let reader = app.scrollViews["Rendered Markdown document"]
        XCTAssertTrue(reader.waitForExistence(timeout: 15))
        if usesWorkspace {
            waitUntilHittable(reader, "An overlaid folder closes once it opens a file")
            if isPad {
                XCTAssertTrue(projects.isHittable, "Library remains available alongside the reader")
                XCTAssertLessThan(projects.frame.midX, report.frame.midX)
            }
            // A portrait iPhone Duo overlays the folder too; elsewhere it stays beside the reader.
            if isPad { XCTAssertTrue(report.isHittable, "Opening a preview keeps its folder visible") }
            if report.isHittable { XCTAssertLessThan(report.frame.midX, reader.frame.midX) }
            attachScreenshot("Workspace library folder and reader")
            let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Folder")).firstMatch
            revealWorkspaceColumn(containing: app.navigationBars["Projects"], in: app)
            revealFolderRow(reports, in: app, searchingDown: false).tap()
            XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["Choose a file"].waitForExistence(timeout: 5), "Changing folders clears the old preview")
            app.buttons["Previous Folder"].tap()
            XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 5))
            revealWorkspaceColumn(containing: projects, in: app); projects.tap()
            XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 5))
        } else {
            app.navigationBars.buttons["Projects"].tap()
            XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 5))
        }
    }

    func testLastFolderRowCanOpenAfterOpeningAReader() {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { if isPad { XCUIDevice.shared.orientation = .portrait } }
        let app = launchDemoReader(filename: "Navigation guide.md")
        XCTAssertTrue(app.buttons["Find in Document"].waitForExistence(timeout: 10))
        // The workspace reader stays in the hierarchy even when the folder is closed on Duo.
        let usesWorkspace = app.otherElements["workspace-reader"].firstMatch.exists
        if isPad { XCTAssertTrue(usesWorkspace, "A landscape iPad shows the split workspace") }
        if usesWorkspace {
            revealWorkspaceColumn(containing: app.navigationBars["Projects"], in: app)
        } else {
            app.navigationBars.buttons["Projects"].tap()
        }
        let folder = usesWorkspace ? app.otherElements["workspace-folder"].collectionViews.firstMatch : app.collectionViews.firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        let lastFile = folder.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Weekly review.md,")).firstMatch
        folder.swipeUp(velocity: .fast)
        folder.swipeUp(velocity: .fast)
        XCTAssertTrue(lastFile.waitForExistence(timeout: 5))
        XCTAssertTrue(lastFile.isHittable)
        lastFile.tap()
        XCTAssertTrue(app.navigationBars["Weekly review.md"].waitForExistence(timeout: 5))
    }

    func testFindAndSameDocumentHeadingLinkInReader() throws {
        continueAfterFailure = false
        let app = launchDemoReader(filename: "Navigation guide.md")
        let localHeading = try revealDocumentLink("Jump to marker 20", in: app, scroll: app.scrollViews["Rendered Markdown document"])
        localHeading.tap()
        XCTAssertTrue(app.staticTexts["Reading marker 20"].waitForExistence(timeout: 5) && app.staticTexts["Reading marker 20"].isHittable,
                      "A same-document heading link must reveal its heading without pushing another reader")
        app.buttons["Find in Document"].tap()
        let query = app.textFields["reader-find-query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5)); query.tap(); query.typeText("Reading marker 20")
        let status = app.staticTexts["reader-find-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        let matchFound = expectation(for: NSPredicate(format: "label == %@", "1 of 1"), evaluatedWith: status)
        wait(for: [matchFound], timeout: 10)
        app.buttons["Next result"].tap() // Dismiss keyboard and reveal the active match.
        XCTAssertTrue(app.staticTexts["Reading marker 20"].isHittable, app.debugDescription)
        attachScreenshot("Find matching rendered heading")
        app.buttons["Done"].tap()
    }

    func testHeadingOutlineAndLinkedDocumentHeadingInReader() throws {
        continueAfterFailure = false
        let app = launchDemoReader(filename: "Navigation guide.md")
        app.buttons["Headings"].tap()
        let outline = app.collectionViews.firstMatch
        XCTAssertTrue(outline.waitForExistence(timeout: 5))
        let last = outline.buttons["Navigation return marker, heading level 2"]
        for _ in 0..<10 { if last.exists && last.isHittable { break }; outline.swipeUp() }
        XCTAssertTrue(last.waitForExistence(timeout: 5) && last.isHittable, app.debugDescription); last.tap()
        let link = try revealDocumentLink("Heading link", in: app, scroll: app.scrollViews["Rendered Markdown document"])
        link.tap()
        XCTAssertTrue(app.navigationBars["Heading notes.md"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Details"].waitForExistence(timeout: 10) && app.staticTexts["Details"].isHittable, app.debugDescription)
        attachScreenshot("Linked document heading navigation")
    }

    func testHardwareKeyboardShortcutsDriveFoldersReaderAndLibrary() throws {
        continueAfterFailure = false
        // Waits allow for loaded CI runners; each shortcut's effect is immediate on a healthy device.
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        waitUntilHittable(projects); projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 30))

        // ⇧⌘. shows and hides hidden files. It comes first because SpringBoard, not the app, gets
        // a first ⌘F, ⌘G or ⇧⌘G after launch; see testReaderShortcutsDriveAnOfflineCopy.
        let hidden = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", ".config,")).firstMatch
        XCTAssertFalse(hidden.exists)
        app.typeKey(".", modifierFlags: [.command, .shift])
        XCTAssertTrue(hidden.waitForExistence(timeout: 20), "⇧⌘. shows hidden files")
        revealFolderRow(hidden, in: app)
        app.typeKey(".", modifierFlags: [.command, .shift])
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: hidden)], timeout: 20)

        // ⌘[ goes back and ⌘↑ opens the enclosing folder, in the stack and the workspace alike.
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Folder")).firstMatch
        let reportsBar = app.navigationBars["Reports"]
        revealFolderRow(reports, in: app).tap()
        XCTAssertTrue(reportsBar.waitForExistence(timeout: 30))
        app.typeKey("[", modifierFlags: .command)
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: reportsBar)], timeout: 20)
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 20))
        revealFolderRow(reports, in: app).tap()
        XCTAssertTrue(reportsBar.waitForExistence(timeout: 30))
        app.typeKey(.upArrow, modifierFlags: .command)
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: reportsBar)], timeout: 20)
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 20))

        // ⇧⌘F focuses the folder's search field.
        app.typeKey("f", modifierFlags: [.command, .shift])
        let search = app.searchFields.firstMatch
        wait(for: [expectation(for: NSPredicate(format: "hasKeyboardFocus == true"), evaluatedWith: search)], timeout: 20)
        app.typeText("Navigation")
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: reports)], timeout: 20)
        let guide = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Navigation guide.md,")).firstMatch
        revealFolderRow(guide, in: app).tap()
        XCTAssertTrue(app.navigationBars["Navigation guide.md"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 30))

        // ⌘F finds; ⌘G, ⇧⌘G and Return move between results.
        app.typeKey("f", modifierFlags: .command)
        let query = app.textFields["reader-find-query"]
        XCTAssertTrue(query.waitForExistence(timeout: 20))
        wait(for: [expectation(for: NSPredicate(format: "hasKeyboardFocus == true"), evaluatedWith: query)], timeout: 20)
        query.typeText("Reading marker 2")
        let status = app.staticTexts["reader-find-status"]
        func expectStatus(_ label: String) {
            wait(for: [expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: status)], timeout: 30)
        }
        expectStatus("1 of 10")
        app.typeKey("g", modifierFlags: .command); expectStatus("2 of 10")
        app.typeKey("g", modifierFlags: [.command, .shift]); expectStatus("1 of 10")
        query.typeText("\n"); expectStatus("2 of 10")
        attachScreenshot("Find driven from the keyboard")
        // ⌘F returns focus to an open Find field.
        app.typeKey("f", modifierFlags: .command)
        wait(for: [expectation(for: NSPredicate(format: "hasKeyboardFocus == true"), evaluatedWith: query)], timeout: 20)
        app.buttons["Done"].tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: query)], timeout: 20)

        // ⌥⌘U switches between Rendered and Source; ⇧⌘J lists headings.
        let sourceMode = app.buttons["Source"], renderedMode = app.buttons["Rendered"]
        app.typeKey("u", modifierFlags: [.command, .option])
        wait(for: [expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: sourceMode)], timeout: 20)
        app.typeKey("u", modifierFlags: [.command, .option])
        wait(for: [expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: renderedMode)], timeout: 20)
        app.typeKey("j", modifierFlags: [.command, .shift])
        let headings = app.navigationBars["Headings"]
        XCTAssertTrue(headings.waitForExistence(timeout: 20))
        // Shortcuts don't act on the reader or folder beneath a sheet they present.
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(headings.exists, "⌘[ is ignored while Headings is open")
        headings.buttons["Done"].tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: headings)], timeout: 20)

        // ⇧⌘O and ⌥⌘L open the library's Offline Files and Downloads.
        app.typeKey("o", modifierFlags: [.command, .shift])
        let offline = app.navigationBars["Offline Files"]
        XCTAssertTrue(offline.waitForExistence(timeout: 20))
        offline.buttons["Done"].tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: offline)], timeout: 20)
        app.typeKey("l", modifierFlags: [.command, .option])
        let downloads = app.navigationBars["Downloads"]
        XCTAssertTrue(downloads.waitForExistence(timeout: 20))
        downloads.buttons["Done"].tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: downloads)], timeout: 20)
        XCTAssertTrue(app.navigationBars["Navigation guide.md"].exists, "Closing a library sheet returns to the reader")
    }

    /// XCTest types Return and Escape as text rather than sending hardware key presses, so opening
    /// the selection and closing Find with Escape are checked on simulators with HID key events.
    func testArrowKeysSelectFilteredRowsAndSubfolderSearchResults() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        waitUntilHittable(projects); projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 30))
        let selected = NSPredicate(format: "selected == true")

        // A synthesized arrow can repeat on a loaded runner, so after the expected presses the
        // test steers toward the row, pressing Down or Up by where the selected row is.
        let rowSelected = app.collectionViews.firstMatch.buttons.matching(selected).firstMatch
        func select(_ row: XCUIElement, pressing key: XCUIKeyboardKey = .downArrow, _ presses: Int = 1) {
            for _ in 0..<presses { app.typeKey(key, modifierFlags: []) }
            for _ in 0..<12 {
                if row.waitForSelection(timeout: 2) { break }
                let up = rowSelected.exists && row.exists && rowSelected.frame.minY > row.frame.minY
                app.typeKey(up ? .upArrow : .downArrow, modifierFlags: [])
            }
            wait(for: [expectation(for: selected, evaluatedWith: row)], timeout: 20)
            XCTAssertEqual(app.collectionViews.firstMatch.buttons.matching(selected).count, 1, "One row is selected at a time")
        }

        // Up and Down move one selection through the rows, and the list keeps it in view.
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Folder")).firstMatch
        let empty = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Empty, Folder")).firstMatch
        XCTAssertTrue(reports.waitForExistence(timeout: 20))
        select(reports, pressing: .downArrow, 3)
        select(empty, pressing: .upArrow, 1)
        XCTAssertFalse(reports.isSelected, "One row is selected at a time")
        let guide = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Navigation guide.md,")).firstMatch
        select(guide, pressing: .downArrow, 13)
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(guide.isHittable && list.frame.contains(guide.frame), "The selected row is scrolled into view")

        let search = app.searchFields.firstMatch
        func leaveSearchField() {
            // Return in the search field ends editing, so the arrows go to the rows again.
            if (search.value(forKey: "hasKeyboardFocus") as? Bool) == true { search.typeText("\n") }
            wait(for: [expectation(for: NSPredicate(format: "hasKeyboardFocus == false"), evaluatedWith: search)], timeout: 20)
        }

        // The arrows belong to the search field while it has focus. ⇧⌘F is pressed again if the
        // first press, right after the list scrolled, didn't reach the field.
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<3 where (search.value(forKey: "hasKeyboardFocus") as? Bool) != true {
            app.typeKey("f", modifierFlags: [.command, .shift])
            _ = XCTWaiter().wait(for: [expectation(for: focused, evaluatedWith: search)], timeout: 10)
        }
        wait(for: [expectation(for: focused, evaluatedWith: search)], timeout: 20)
        app.typeText("notes")
        let heading = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Heading notes.md,")).firstMatch
        let linked = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Linked notes.md,")).firstMatch
        XCTAssertTrue(linked.waitForExistence(timeout: 20))
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertEqual(search.value(forKey: "hasKeyboardFocus") as? Bool, true)
        XCTAssertFalse(heading.isSelected, "Down stays in the focused search field")

        // Filtered rows, then subfolder search results.
        leaveSearchField()
        select(heading)
        select(linked)
        app.buttons["Subfolders"].tap()
        let nested = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Linked notes.md,", "In Reports")).firstMatch
        XCTAssertTrue(nested.waitForExistence(timeout: 30), "Subfolder results list the nested note")
        // Results stream in; walk them once the search has finished.
        let finished = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Searched ")).firstMatch
        XCTAssertTrue(finished.waitForExistence(timeout: 60), "The subfolder search finishes")
        leaveSearchField()
        select(nested, pressing: .downArrow, 0)
        attachScreenshot("Subfolder search result selected with the arrow keys")
    }

    func testWrapLinesToggleAndPreferenceSurviveReopeningSource() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        func openExample() {
            let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
            XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Example.swift,")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            revealFolderRow(row, in: app).tap()
            XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 15))
        }
        let toggle = app.descendants(matching: .any).matching(identifier: "Wrap Lines").firstMatch
        openExample()
        let source = app.textViews["Bounded source text"]
        app.buttons["Document actions"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), app.debugDescription)
        // Native source keeps a fixed viewport; hosted tests verify the changing
        // text-container dimensions and actual horizontal scrolling.
        let initial = toggle.isSelected
        toggle.tap()
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let original = source.value as? String
        XCTAssertNotNil(original)
        attachScreenshot("Source after toggling line wrapping")
        app.buttons["Document actions"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let changed = toggle.isSelected
        XCTAssertNotEqual(changed, initial)
        dismissDocumentActions(in: app)
        app.terminate(); app.launch(); openExample()
        app.buttons["Document actions"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.isSelected, changed, "Preference must survive app relaunch")
        toggle.tap()
        XCTAssertEqual(source.value as? String, original)
    }

    func testHTMLRenderedSourceAndRefresh() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Preview.html,")).firstMatch
        revealFolderRow(row, in: app).tap()
        XCTAssertTrue(app.buttons["Source"].waitForExistence(timeout: 10))
        // Each render starts a new WebKit content process. Wait past the app's 30-second
        // rendering guard so a slow launch is judged by the app, not by a shorter test timeout.
        let rendering: TimeInterval = 35
        XCTAssertTrue(app.webViews.staticTexts["HTML preview"].waitForExistence(timeout: rendering), app.debugDescription)
        XCTAssertTrue(app.webViews.staticTexts["Sample table"].exists, app.debugDescription)
        attachScreenshot("HTML rendered page")
        app.buttons["Source"].tap()
        let source = app.textViews["Bounded source text"]
        XCTAssertTrue(source.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue((source.value as? String ?? "").hasPrefix("<!doctype html>"))
        XCTAssertTrue((source.value as? String ?? "").contains("café 東京 🌍"))
        XCTAssertTrue((source.value as? String ?? "").hasSuffix("</body></html>"))
        attachScreenshot("HTML original highlighted source")
        app.buttons["Document actions"].tap(); app.buttons["Copy Source"].tap()
        app.buttons["Document actions"].tap()
        XCTAssertTrue(app.buttons["Source Copied"].waitForExistence(timeout: 5))
        dismissDocumentActions(in: app)
        app.buttons["Rendered"].tap()
        XCTAssertTrue(app.webViews.staticTexts["HTML preview"].waitForExistence(timeout: rendering), app.debugDescription)
        app.buttons["Document actions"].tap(); app.buttons["Refresh"].tap()
        XCTAssertTrue(app.webViews.staticTexts["HTML preview"].waitForExistence(timeout: rendering), app.debugDescription)
    }

    func testDemoAudioAndVideoHaveNativePlaybackControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        for filename in ["Sample audio.m4a", "Sample video.mp4"] {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", filename + ",")).firstMatch
            revealFolderRow(row, in: app).tap()
            let video = filename.hasSuffix(".mp4")
            XCTAssertTrue(app.sliders["Playback position"].waitForExistence(timeout: 20), app.debugDescription)
            let play = app.buttons["Play"]
            XCTAssertTrue(play.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(play.isHittable, app.debugDescription)
            attachScreenshot(filename + " native controls")
            play.tap()
            XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5), app.debugDescription)
            app.buttons["Pause"].tap()
            if video {
                let fullscreen = app.buttons["Full Screen"]
                XCTAssertGreaterThanOrEqual(fullscreen.frame.minY, app.sliders["Playback position"].frame.maxY,
                                            "Fullscreen belongs with transport controls, outside the video")
                app.buttons["Full Screen"].tap()
                let close = app.buttons.matching(NSPredicate(format: "label IN %@", ["Close", "Done"])).firstMatch
                XCTAssertTrue(close.waitForExistence(timeout: 10), app.debugDescription)
                XCTAssertFalse(app.sliders["Playback position"].exists, "Fullscreen must use native iOS transport controls")
                attachScreenshot("Native iOS fullscreen player")
                close.tap()
                XCTAssertTrue(app.buttons["Full Screen"].waitForExistence(timeout: 10), app.debugDescription)
                app.buttons["Full Screen"].tap()
                XCTAssertTrue(close.waitForExistence(timeout: 10), "Native dismissal must allow opening fullscreen again")
                close.tap()
            }
            app.buttons["Document actions"].tap(); app.buttons["Refresh"].tap()
            XCTAssertTrue(play.waitForExistence(timeout: 10), app.debugDescription)
            app.navigationBars.buttons["Projects"].tap()
        }
    }

    func testLongJSONAndSVGRenderedSourcePreview() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let json = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Long lines.json,")).firstMatch
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        revealFolderRow(json, in: app).tap()
        let source = app.textViews["Bounded source text"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        XCTAssertTrue((source.value as? String)?.hasPrefix("{\n  \"version\": 1,") == true)
        XCTAssertTrue((source.value as? String)?.hasSuffix("\"ready\": true\n}\n") == true)
        attachScreenshot("Long JSON bounded source")
        app.buttons["Document actions"].tap(); app.buttons["Copy Source"].tap()
        app.buttons["Document actions"].tap()
        XCTAssertTrue(app.buttons["Source Copied"].waitForExistence(timeout: 5))
        dismissDocumentActions(in: app)
        app.navigationBars.buttons["Projects"].tap()
        let svg = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Icon.svg,")).firstMatch
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        // Back preserves the folder position at Long lines.json; Icon.svg is above it.
        revealFolderRow(svg, in: app, searchingDown: false).tap()
        let image = app.descendants(matching: .any).matching(identifier: "Rendered SVG image").firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 15), app.debugDescription)
        // The placeholder shows its spinner only after 1.5 seconds, so a wait for the spinner to go can
        // pass before it has appeared. Its text is there from the start (docs/CI_HISTORY.md, 20 November 2026).
        let preparing = app.descendants(matching: .any).matching(identifier: "Preparing image…").firstMatch
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(image.exists && image.isHittable, app.debugDescription)
        // WebKit can expose the element before its first paint, so sample until the SVG is visible.
        func purplePixels() throws -> Int {
            let pixels = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
            let width = pixels.width, height = pixels.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(pixels, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            return stride(from: width * (height / 4) * 4, to: width * (height * 3 / 4) * 4, by: 4).filter {
                bytes[$0+2] > 180 && bytes[$0] > 60 && bytes[$0] < 180 && bytes[$0+1] < 120
            }.count
        }
        var purple = try purplePixels()
        let paintDeadline = Date().addingTimeInterval(10)
        while purple <= 5_000, Date() < paintDeadline {
            Thread.sleep(forTimeInterval: 0.25)
            purple = try purplePixels()
        }
        attachScreenshot("SVG rendered image")
        XCTAssertGreaterThan(purple, 5_000, "Wait for visible SVG pixels, not just a WebKit accessibility element")
        let canvas = app.buttons["svg-canvas-toggle"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCTAssertEqual(canvas.label, "Switch to dark canvas")
        canvas.tap()
        XCTAssertEqual(canvas.label, "Switch to light canvas")
        XCTAssertTrue(image.isHittable)
        attachScreenshot("SVG on dark canvas")
        canvas.tap()
        XCTAssertEqual(canvas.label, "Switch to dark canvas")
        app.buttons["Source"].tap()
        let xml = app.textViews["Bounded source text"]
        XCTAssertTrue(xml.waitForExistence(timeout: 10))
        XCTAssertTrue((xml.value as? String ?? "").hasPrefix("<svg xmlns="))
        attachScreenshot("SVG original source")
        app.buttons["Find in Source"].tap()
        let query = app.textFields["reader-find-query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.tap()
        query.typeText("xmlns")
        let status = app.staticTexts["reader-find-status"]
        wait(for: [expectation(for: NSPredicate(format: "label == %@", "1 of 1"), evaluatedWith: status)], timeout: 10)
        app.buttons["Next result"].tap() // Keep Find open and uncover the mode picker below the keyboard.
        waitUntilHittable(app.buttons["Rendered"])
        app.buttons["Rendered"].tap()
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        XCTAssertTrue(image.waitForExistence(timeout: 10))
    }
    func testRecentSwipeRemovesOnlyEntryAndReaderDisconnectReturnsHome() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Weekly review.md,")).firstMatch
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        revealFolderRow(report, in: app).tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        app.buttons["Document actions"].tap(); app.buttons["Disconnect"].tap()
        XCTAssertTrue(app.navigationBars["RemoteFiles"].waitForExistence(timeout: 10))
        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recent-")).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        if !recent.isHittable { app.swipeUp() }
        recent.swipeLeft()
        if app.buttons["Remove from Recents"].exists { app.buttons["Remove from Recents"].tap() }
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))
        if !projects.isHittable { app.swipeDown() }; projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        revealFolderRow(report, in: app).tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15), "Remote document must still exist after recent removal")
    }
    func testDisconnectFromNestedFolderClearsStackAndReconnectsFromHome() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports,")).firstMatch
        XCTAssertTrue(reports.waitForExistence(timeout: 10)); reports.tap()
        XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 10))
        app.buttons["Folder actions"].tap(); app.buttons["Disconnect"].tap()
        XCTAssertTrue(app.navigationBars["RemoteFiles"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.navigationBars.buttons["Projects"].exists)
        XCTAssertTrue(projects.isHittable); projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars.buttons["RemoteFiles"].exists)
    }
    /// Copy to Server puts a file in the folder chosen for it without leaving the folder it was started
    /// from, asks before taking a name that is already there, and lists both copies in Transfers.
    func testCopyToServerPutsAFileInTheChosenFolderAndAsksAboutATakenName() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Studio Server")).firstMatch
        XCTAssertTrue(reports.waitForExistence(timeout: 15)); reports.tap()
        XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 10))
        let file = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Linked notes.md")).firstMatch
        func copyToEmptyFolder() {
            XCTAssertTrue(file.waitForExistence(timeout: 10)); file.press(forDuration: 1.2)
            let copy = app.buttons["Copy to Server…"]
            XCTAssertTrue(copy.waitForExistence(timeout: 10), app.debugDescription); copy.tap()
            let server = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Studio Server · Demo, demo.invalid")).firstMatch
            XCTAssertTrue(server.waitForExistence(timeout: 10), app.debugDescription); server.tap()
            let empty = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Empty,")).firstMatch
            XCTAssertTrue(empty.waitForExistence(timeout: 15), app.debugDescription); empty.tap()
            XCTAssertTrue(app.navigationBars["Empty"].waitForExistence(timeout: 15), app.debugDescription)
            let here = app.buttons["copy-here"]
            XCTAssertTrue(here.waitForExistence(timeout: 15), app.debugDescription)
            waitUntilHittable(here, app.debugDescription); here.tap()
        }
        copyToEmptyFolder()
        // The folder the copy was started from is still on screen.
        XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 15), app.debugDescription)
        // A second copy of the same file finds its name taken and asks.
        copyToEmptyFolder()
        let keepBoth = app.buttons["Keep Both"]
        XCTAssertTrue(keepBoth.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "is already in this folder")).firstMatch.exists, app.debugDescription)
        keepBoth.tap()
        XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 15), app.debugDescription)

        // Home is a screen back on a stack, and the library column in the workspace.
        let back = app.navigationBars.buttons["RemoteFiles"]
        if back.exists { back.tap() }
        let transfers = app.buttons["transfer-manager"].firstMatch
        revealWorkspaceColumn(containing: transfers, in: app)
        transfers.tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
        let second = app.staticTexts["Linked notes 2.md"]
        XCTAssertTrue(second.waitForExistence(timeout: 20), "The second copy is kept beside the first under a numbered name. " + app.debugDescription)
        XCTAssertTrue(app.staticTexts["Linked notes.md"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Copied · Empty on Studio Server")).firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        // Leave the list as it was found, so that Home has no Transfers button for other journeys.
        app.buttons["Delete All"].firstMatch.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@", "Delete All")).allElementsBoundByIndex.last
        XCTAssertNotNil(confirm); confirm?.tap()
        XCTAssertTrue(app.staticTexts["No Transfers"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Done"].tap()

        // Both copies are in the folder they were sent to.
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        revealWorkspaceColumn(containing: projects, in: app)
        projects.tap()
        let empty = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Empty,")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 15)); empty.tap()
        XCTAssertTrue(app.navigationBars["Empty"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Linked notes.md")).firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Linked notes 2.md")).firstMatch.exists, app.debugDescription)
    }
    func testSearchingSubfoldersFindsNestedNamesKeepsResultsAndSwitchesBack() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap(); search.typeText("review")
        let subfolders = app.buttons["Subfolders"]
        XCTAssertTrue(subfolders.waitForExistence(timeout: 5), app.debugDescription); subfolders.tap()

        let nested = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Quarterly review.md,")).firstMatch
        XCTAssertTrue(nested.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(nested.label.contains("In Reports/2026"), nested.label)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Weekly review.md,", "In Reports")).firstMatch.exists)
        let summary = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Searched 7 folders")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "Projects, its five folders and Reports/2026; the link to Reports is not followed")
        XCTAssertTrue(summary.isHittable, "The summary stays visible above the keyboard")
        search.typeText("\n")
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Subfolder search results"; capture.lifetime = .keepAlways; add(capture)

        // Tap the title itself: the combined accessibility row's center falls between its
        // two text lines on the physical iPhone and does not activate the link.
        let title = nested.staticTexts["Quarterly review.md"].firstMatch
        waitUntilHittable(title); title.tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        // In the iPad workspace the folder stays beside the reader, and its title opens the folder menu rather
        // than going back; on a stack, go back to the folder.
        if !app.descendants(matching: .any).matching(identifier: "workspace-folder").firstMatch.exists {
            XCTAssertTrue(app.navigationBars.buttons["Projects"].waitForExistence(timeout: 5)); app.navigationBars.buttons["Projects"].tap()
        }
        // Searching again would show its status for at least the pause before listing.
        let searching = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Searching")).firstMatch
        for _ in 0..<20 {
            XCTAssertFalse(searching.exists, "Coming back shows the finished search instead of searching again")
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(nested.exists && summary.exists, "Results stay after opening one")

        app.buttons["This Folder"].tap()
        // Weekly review is among the subfolder results too, so its row says nothing about which scope shows:
        // wait for the nested result to go instead.
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: nested)
        gone.expectationDescription = "This Folder filters only the folder's own names"
        wait(for: [gone], timeout: 10)
        let filtered = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Weekly review.md,")).firstMatch
        XCTAssertTrue(filtered.exists)
    }

    func testContentSearchShowsSourceSnippetsAndKeepsResultsWhenOpeningAFile() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { if isPad { XCUIDevice.shared.orientation = .portrait } }
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        waitUntilHittable(projects); projects.tap()
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Folder")).firstMatch
        waitUntilHittable(reports); reports.tap()
        let usesWorkspace = app.staticTexts["Choose a file"].waitForExistence(timeout: 2)
        if isPad { XCTAssertTrue(usesWorkspace, "A landscape iPad shows the split workspace") }
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap(); search.typeText("distance disappear")
        app.buttons["Contents"].tap()
        // Demo indexes survive other journeys. Choose the live walk explicitly when one exists.
        if app.buttons["Live"].waitForExistence(timeout: 3) {
            XCTAssertTrue(app.buttons["Saved"].isSelected)
            app.buttons["Live"].tap()
        }
        let nested = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Quarterly review.md,")).firstMatch
        XCTAssertTrue(nested.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(nested.label.contains("In 2026")); XCTAssertTrue(nested.label.contains("Line 13"))
        XCTAssertTrue(nested.label.contains("Good tools make the distance disappear."))
        let summary = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Searched 2 folders. Checked 5 files.")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 10), app.debugDescription)
        search.typeText("\n")
        attachScreenshot("File contents search results")
        nested.tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        let status = app.staticTexts["reader-find-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "label BEGINSWITH '1 of '"), evaluatedWith: status)
        waitForExpectations(timeout: 10)
        XCTAssertTrue((status.value as? String)?.contains("Good tools make the distance disappear.") == true,
                      "The verified passage is available to VoiceOver at the Find status")
        if !usesWorkspace { app.navigationBars.buttons["Reports"].tap() }
        // A portrait iPhone Duo closes its folder overlay over the reader; bring it back.
        if usesWorkspace { revealWorkspaceColumn(containing: nested, in: app) }
        XCTAssertTrue(nested.exists && summary.exists, "The completed content search remains when its result opens")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Searching…")).firstMatch.exists)
        app.buttons["This Folder"].tap()
        XCTAssertTrue(app.staticTexts["No matching names"].waitForExistence(timeout: 5), "Contents are not file names")
    }

    func testSavedSearchIndexBuildsReopensWithTheSameSnapshotAndDeletes() throws {
        exerciseSavedSearchIndex(exportOriginal: false)
    }

    func testSavedSearchIndexReopenedResultExportsOriginal() throws {
        exerciseSavedSearchIndex(exportOriginal: true)
    }

    /// In the split view the search field and Folder actions stay in the folder
    /// column. It has a clear button instead of the compact search's Cancel.
    private func clearWorkspaceSearch(in app: XCUIApplication, folder: String) {
        let bar = app.navigationBars[folder]
        let field = bar.searchFields.firstMatch
        let clear = field.buttons["Clear text"]
        if !clear.exists { field.tap() }
        XCTAssertTrue(clear.waitForExistence(timeout: 5)); clear.tap()
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        waitUntilHittable(bar.buttons["Folder actions"])
    }

    /// A compact reader navigates back. A workspace keeps the folder and
    /// reader side by side, with the same result selected in Contents.
    private func closeRestoredSavedSearch(in app: XCUIApplication, folder: String, query: String,
                                          filename: String, location: String) {
        let result = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", filename + ",")).firstMatch
        let workspace = app.otherElements["workspace-reader"].firstMatch.exists
        if workspace {
            revealWorkspaceColumn(containing: result, in: app)
        } else {
            let back = app.navigationBars.buttons[folder]
            XCTAssertTrue(back.waitForExistence(timeout: 5)); back.tap()
        }
        XCTAssertTrue(result.waitForSelection(timeout: 10), app.debugDescription)
        XCTAssertTrue(result.label.contains(location), result.label)
        XCTAssertEqual(app.searchFields.firstMatch.value as? String, query)
        XCTAssertTrue(app.buttons["Saved"].isSelected)
        if workspace {
            attachScreenshot("Saved result selected beside its reader")
            clearWorkspaceSearch(in: app, folder: folder)
            return
        }
        let close = app.navigationBars[folder].buttons.matching(
            NSPredicate(format: "label IN %@", ["Close", "Cancel"])).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5)); close.tap()
    }

    // Each journey creates and reopens its own snapshot. Keep the native Files picker
    // independent of deletion so both fit the unchanged per-method CI deadline.
    private func exerciseSavedSearchIndex(exportOriginal: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Folder")).firstMatch
        func openReports() {
            waitUntilHittable(projects); projects.tap()
            revealFolderRow(reports, in: app).tap()
        }
        openReports()

        let indexList = app.collectionViews["saved-search-index-list"]
        let date = app.staticTexts["saved-search-index-date"]
        let build = app.buttons["Build Index"]
        let rebuild = app.buttons["Rebuild Index"]
        let delete = app.buttons["Delete Index"]
        let search = app.searchFields.matching(NSPredicate(format: "placeholderValue == %@", "Search saved contents")).firstMatch
        let result = app.buttons["saved-search-result-/Projects/Reports/2026/Quarterly review.md"]

        func openIndex() {
            let actions = app.buttons["Folder actions"]
            waitUntilHittable(actions); actions.tap()
            let saved = app.buttons["Saved Search Index"]
            XCTAssertTrue(saved.waitForExistence(timeout: 5)); saved.tap()
            XCTAssertTrue(app.navigationBars["Saved Search Index"].waitForExistence(timeout: 10))
            XCTAssertTrue(indexList.waitForExistence(timeout: 5), app.debugDescription)
        }
        func reveal(_ element: XCUIElement, down: Bool = true) {
            for _ in 0..<16 {
                let bottom = search.exists && search.frame.minY > indexList.frame.midY
                    ? min(indexList.frame.maxY, search.frame.minY - 12) : indexList.frame.maxY
                if element.exists, element.isHittable,
                   element.frame.minY >= indexList.frame.minY, element.frame.maxY <= bottom { return }
                let start = indexList.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: down ? 0.7 : 0.3))
                let end = indexList.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: down ? 0.3 : 0.7))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            XCTFail("Could not reveal saved-index control or result.\n" + app.debugDescription)
        }
        func closeIndex() {
            // iOS hides the sheet navigation bar while its search presentation is active.
            let closeSearch = app.buttons["close"]
            if closeSearch.exists { closeSearch.tap() }
            let done = app.navigationBars["Saved Search Index"].buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5)); done.tap()
        }
        func querySavedContents() {
            XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
            search.tap(); search.typeText("distance disappear\n")
            reveal(result)
            XCTAssertTrue(result.label.contains("Line 13"), result.label)
            XCTAssertTrue(result.label.contains("Good tools make the distance disappear."), result.label)
        }

        openIndex()
        // Demo storage is persistent too; remove only this synthetic folder's previous run.
        if date.waitForExistence(timeout: 3) {
            reveal(delete); delete.tap()
            XCTAssertTrue(build.waitForExistence(timeout: 5))
        }
        reveal(build); build.tap()
        XCTAssertTrue(rebuild.waitForExistence(timeout: 45), "A completed build must expose rebuild and deletion.\n" + app.debugDescription)
        reveal(date, down: false)
        let savedDate = date.label
        XCTAssertTrue(savedDate.hasSuffix("5 files"), savedDate)
        querySavedContents()
        attachScreenshot("Persistent search index with saved source matches")
        closeIndex()

        app.terminate(); app.launch()
        openReports()
        if !exportOriginal {
            let field = app.searchFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap(); field.typeText("distance disappear")
            app.buttons["Contents"].tap()
            XCTAssertTrue(app.buttons["Saved"].waitForSelection(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.staticTexts["Checked 5 files."].waitForExistence(timeout: 10), app.debugDescription)
            if app.otherElements["workspace-folder"].firstMatch.exists {
                clearWorkspaceSearch(in: app, folder: "Reports")
            } else {
                app.buttons["Cancel"].tap()
            }
        }
        openIndex()
        XCTAssertTrue(date.waitForExistence(timeout: 10))
        XCTAssertEqual(date.label, savedDate, "Relaunching loads the saved snapshot without rebuilding it")
        querySavedContents()
        result.tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        if exportOriginal {
            let export = app.buttons["Save Original to Files"]
            XCTAssertTrue(export.waitForExistence(timeout: 5) && export.isEnabled)
            export.tap()
            XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 45),
                          "An indexed result inside the connection boundary must still export.\n" + app.debugDescription)
            attachScreenshot("Indexed original file native Save to Files picker")
            cancelOriginalExport(in: app)
            XCTAssertTrue(app.navigationBars["Quarterly review.md"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.scrollViews["Rendered Markdown document"].exists)
            let ready = expectation(for: NSPredicate(format: "exists == true AND enabled == true"), evaluatedWith: export)
            wait(for: [ready], timeout: 5)
            return
        }
        closeRestoredSavedSearch(in: app, folder: "Reports", query: "distance disappear",
                                 filename: "Quarterly review.md", location: "Line 13")
        openIndex()
        // Two demo reports list a size and modification date, so Update keeps them; three have no date.
        let update = app.buttons["Update Index"]
        let summary = app.staticTexts["saved-search-index-summary"]
        // The list creates rows only near the screen: bring the build controls into view first.
        reveal(rebuild); reveal(update); update.tap()
        // Rebuild is replaced by Cancel Build until the update has been saved.
        XCTAssertTrue(rebuild.waitForExistence(timeout: 45), "The update must finish.\n" + app.debugDescription)
        reveal(summary)
        XCTAssertEqual(summary.label, "Read 3 new or changed files and kept 2 unchanged.")
        attachScreenshot("Updated search index keeping unchanged files")
        reveal(date, down: false)
        XCTAssertTrue(date.label.hasSuffix("5 files"), date.label)
        querySavedContents()
        reveal(delete, down: false); delete.tap()
        XCTAssertTrue(build.waitForExistence(timeout: 5))
        XCTAssertFalse(result.exists, "Deleting the index clears its extracted matches")
        closeIndex()
        openIndex()
        reveal(build)
        XCTAssertFalse(date.exists, "Deletion persists after reopening the sheet")
        XCTAssertFalse(rebuild.exists)
        XCTAssertFalse(delete.exists)
        closeIndex()
    }

    /// Demo-only `--index-update-interval 0` makes every saved index old enough to update.
    func testSavedSearchIndexUpdatesAutomaticallyWhenItsFolderOpens() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo", "--index-update-interval", "0"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Folder")).firstMatch
        func openReports() {
            waitUntilHittable(projects); projects.tap()
            revealFolderRow(reports, in: app).tap()
        }
        let list = app.collectionViews["saved-search-index-list"]
        let date = app.staticTexts["saved-search-index-date"]
        let build = app.buttons["Build Index"]
        let rebuild = app.buttons["Rebuild Index"]
        let delete = app.buttons["Delete Index"]
        let automatic = app.switches["Update Automatically"]
        let summary = app.staticTexts["saved-search-index-automatic-summary"]
        let expected = "Updated automatically. Read 3 new or changed files and kept 2 unchanged."
        func openIndex() {
            let actions = app.buttons["Folder actions"]
            waitUntilHittable(actions); actions.tap()
            let saved = app.buttons["Saved Search Index"]
            XCTAssertTrue(saved.waitForExistence(timeout: 5)); saved.tap()
            XCTAssertTrue(app.navigationBars["Saved Search Index"].waitForExistence(timeout: 10))
            XCTAssertTrue(list.waitForExistence(timeout: 5), app.debugDescription)
        }
        func reveal(_ element: XCUIElement, down: Bool = true) {
            for _ in 0..<16 {
                if element.exists, element.isHittable,
                   element.frame.minY >= list.frame.minY, element.frame.maxY <= list.frame.maxY { return }
                let start = list.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: down ? 0.7 : 0.3))
                let end = list.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: down ? 0.3 : 0.7))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            XCTFail("Could not reveal saved-index control.\n" + app.debugDescription)
        }
        func toggleAutomatic(to value: String) {
            reveal(automatic)
            // The rows above this one are still being inserted or scrolled into place right after
            // a build, and a touch on a moving row is swallowed. Require two readings of the same
            // frame a quarter of a second apart before tapping; the bound is a hang guard.
            let still = expectation(for: NSPredicate { _, _ in
                let before = automatic.frame
                Thread.sleep(forTimeInterval: 0.25)
                return automatic.exists && automatic.isHittable && automatic.frame == before
            }, evaluatedWith: automatic)
            still.expectationDescription = "Update Automatically row stops moving"
            wait(for: [still], timeout: 15)
            pressSwitch(automatic, name: "Update Automatically")
            // Long enough that a failure means the press had no effect, not that the value was late on
            // a loaded runner; see "Saved-index automatic switch" in docs/CI_HISTORY.md.
            wait(for: [expectation(for: NSPredicate(format: "value == %@", value), evaluatedWith: automatic)], timeout: 30)
        }
        func closeIndex() {
            let done = app.navigationBars["Saved Search Index"].buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5)); done.tap()
        }

        openReports()
        openIndex()
        // Demo storage is persistent; remove only this synthetic folder's previous run.
        if date.waitForExistence(timeout: 3) {
            reveal(delete); delete.tap()
            XCTAssertTrue(build.waitForExistence(timeout: 5))
        }
        XCTAssertFalse(automatic.exists, "There is nothing to update before an index is built")
        reveal(build); build.tap()
        XCTAssertTrue(rebuild.waitForExistence(timeout: 45), "The build must finish.\n" + app.debugDescription)
        reveal(automatic)
        XCTAssertEqual(automatic.value as? String, "0", "Automatic updates are opt-in")
        // Turning it on updates an index that is already old enough straight away.
        toggleAutomatic(to: "1")
        reveal(rebuild, down: false)
        XCTAssertTrue(summary.waitForExistence(timeout: 45), "The automatic update must finish.\n" + app.debugDescription)
        XCTAssertEqual(summary.label, expected)
        closeIndex()

        // After a relaunch, opening the folder alone updates the index in the background.
        app.terminate(); app.launch()
        openReports()
        let actions = app.buttons["Folder actions"]
        waitUntilHittable(actions)
        openIndex()
        reveal(rebuild)
        XCTAssertTrue(summary.waitForExistence(timeout: 45),
                      "Opening the folder must update the index without opening this sheet.\n" + app.debugDescription)
        XCTAssertEqual(summary.label, expected)
        attachScreenshot("Saved search index updated automatically when its folder opened")

        // A manual update replaces the automatic result. Reopening the folder from the listing
        // cache, without listing it again, must still update the index.
        let update = app.buttons["Update Index"]
        reveal(update, down: false); update.tap()
        XCTAssertTrue(app.staticTexts["saved-search-index-summary"].waitForExistence(timeout: 45), app.debugDescription)
        XCTAssertFalse(summary.exists)
        closeIndex()
        let back = app.navigationBars.buttons["Projects"]
        if back.waitForExistence(timeout: 5) { back.tap() }
        revealFolderRow(reports, in: app).tap()
        openIndex()
        reveal(rebuild)
        XCTAssertTrue(summary.waitForExistence(timeout: 45),
                      "Reopening a cached folder must update the index too.\n" + app.debugDescription)
        reveal(automatic)
        XCTAssertEqual(automatic.value as? String, "1", "The setting persists across launches")
        toggleAutomatic(to: "0")
        reveal(delete, down: false); delete.tap()
        XCTAssertTrue(build.waitForExistence(timeout: 5))
        XCTAssertFalse(automatic.exists)
        closeIndex()
    }

    func testPDFPageIndicatorJumpsAndFindCloses() {
        continueAfterFailure = false
        let app = launchDemoSearchSamples()
        let file = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Text sample.pdf,")).firstMatch
        waitUntilHittable(file)
        file.tap()
        let indicator = app.staticTexts["PDF page indicator"]
        XCTAssertTrue(indicator.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(indicator.label, "Page 1 of 2")
        app.buttons["Go to Page"].tap()
        let alert = app.alerts["Go to Page"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let field = alert.textFields.firstMatch
        field.tap()
        field.typeText("2")
        alert.buttons["Go"].tap()
        wait(for: [expectation(for: NSPredicate(format: "label == %@", "Page 2 of 2"), evaluatedWith: indicator)], timeout: 10)
        app.buttons["Find in PDF"].tap()
        let query = app.textFields["reader-find-query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.tap()
        query.typeText("invoice")
        let status = app.staticTexts["reader-find-status"]
        wait(for: [expectation(for: NSPredicate(format: "label == %@", "1 of 1"), evaluatedWith: status)], timeout: 10)
        app.buttons["Done"].tap()
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
    }

    func testLivePDFAndOCRSearchFindsPagesWithExplicitOptions() throws {
        continueAfterFailure = false
        let app = launchDemoSearchSamples()

        func liveResult(_ filename: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", filename + ",")).firstMatch
        }
        func searchContents() {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap(); search.typeText("INVOICE")
            let contents = app.buttons["Contents"]
            XCTAssertTrue(contents.waitForExistence(timeout: 5)); contents.tap()
            if app.buttons["Live"].waitForExistence(timeout: 3) { app.buttons["Live"].tap() }
            search.typeText("\n")
        }
        func closeLiveSearch() {
            // UIKit exposes this as Close or Cancel depending on the search bar presentation.
            let close = app.navigationBars["Search samples"].buttons.matching(
                NSPredicate(format: "label IN %@", ["Close", "Cancel"])).firstMatch
            XCTAssertTrue(close.waitForExistence(timeout: 5)); close.tap()
            XCTAssertTrue(app.navigationBars["Search samples"].waitForExistence(timeout: 5))
        }
        func enableLiveOption(_ title: String) {
            let actions = app.buttons["Folder actions"]
            waitUntilHittable(actions); actions.tap()
            let options = app.buttons["Search Options"]
            XCTAssertTrue(options.waitForExistence(timeout: 5)); options.tap()
            // Native menu toggles use button semantics; a switch is used in form presentations.
            let button = app.buttons[title]
            let option = button.waitForExistence(timeout: 2) ? button : app.switches[title]
            XCTAssertTrue(option.waitForExistence(timeout: 5)); option.tap()
        }

        searchContents()
        XCTAssertTrue(app.staticTexts["No matching contents"].waitForExistence(timeout: 15),
                      "PDFs and images are excluded until their extraction options are enabled")
        XCTAssertFalse(liveResult("Text sample.pdf").exists)
        XCTAssertFalse(liveResult("Scanned sample.pdf").exists)
        XCTAssertFalse(liveResult("Image sample.png").exists)
        closeLiveSearch()
        enableLiveOption("Include PDF Text")
        enableLiveOption("Recognize Text in Images and Scans")
        searchContents()
        let expected = [("Text sample.pdf", "Page 2"), ("Scanned sample.pdf", "Page 1"), ("Image sample.png", "Line 1")]
        for (filename, location) in expected {
            let result = liveResult(filename)
            XCTAssertTrue(result.waitForExistence(timeout: 45), "Missing live PDF/OCR result: \(filename).\n" + app.debugDescription)
            XCTAssertTrue(result.label.contains(location), result.label)
            XCTAssertTrue(result.label.localizedCaseInsensitiveContains("SEARCHABLE INVOICE"), result.label)
        }
        attachScreenshot("PDF and OCR live search on device")
        // The embedded-text match is on page 2; its result opens there rather than at page 1.
        liveResult("Text sample.pdf").tap()
        let indicator = app.staticTexts["PDF page indicator"]
        XCTAssertTrue(indicator.waitForExistence(timeout: 15), app.debugDescription)
        let onMatchPage = expectation(for: NSPredicate(format: "label == %@", "Page 2 of 2"), evaluatedWith: indicator)
        wait(for: [onMatchPage], timeout: 10)
        attachScreenshot("PDF search result opened at its matching page")
        let back = app.navigationBars.buttons["Search samples"]
        XCTAssertTrue(back.waitForExistence(timeout: 5)); back.tap()
        XCTAssertTrue(liveResult("Text sample.pdf").waitForExistence(timeout: 10), "Completed results remain after returning")
        closeLiveSearch()
    }

    func testSavedPDFAndOCRIndexPersistsRecognizedContents() throws {
        continueAfterFailure = false
        let app = launchDemoSearchSamples()
        let expected = [("Text sample.pdf", "Page 2"), ("Scanned sample.pdf", "Page 1"), ("Image sample.png", "Line 1")]
        app.buttons["Folder actions"].tap()
        let saved = app.buttons["Saved Search Index"]
        XCTAssertTrue(saved.waitForExistence(timeout: 5)); saved.tap()
        XCTAssertTrue(app.navigationBars["Saved Search Index"].waitForExistence(timeout: 10))
        let list = app.collectionViews["saved-search-index-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let search = app.searchFields.matching(NSPredicate(format: "placeholderValue == %@", "Search saved contents")).firstMatch
        func reveal(_ element: XCUIElement, down: Bool = true) {
            for _ in 0..<16 {
                let bottom = search.exists && search.frame.minY > list.frame.midY
                    ? min(list.frame.maxY, search.frame.minY - 12) : list.frame.maxY
                if element.exists, element.isHittable,
                   element.frame.minY >= list.frame.minY, element.frame.maxY <= bottom { return }
                let start = list.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: down ? 0.7 : 0.3))
                let end = list.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: down ? 0.3 : 0.7))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            XCTFail("Could not reveal PDF/OCR index control or result.\n" + app.debugDescription)
        }
        let date = app.staticTexts["saved-search-index-date"]
        let delete = app.buttons["Delete Index"]
        let build = app.buttons["Build Index"]
        if date.waitForExistence(timeout: 3) {
            // Only this synthetic folder's saved index is replaced or removed.
            reveal(delete); delete.tap()
            XCTAssertTrue(build.waitForExistence(timeout: 5))
        }
        // Extraction choices sit under Options, collapsed by default.
        let options = app.buttons["Options"]
        reveal(options); options.tap()
        let ocr = app.switches["Recognize Text in Images and Scans"]
        reveal(ocr)
        // Deleting a previous index keeps its extraction settings in this sheet.
        // Always exercise the off-to-on transition, even after an interrupted run.
        if ocr.value as? String == "1" { pressSwitch(ocr, name: "Reset OCR") }
        XCTAssertEqual(ocr.value as? String, "0")
        pressSwitch(ocr, name: "OCR")
        // SwiftUI's labelled row can publish the new value after the tap returns.
        let ocrEnabled = expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: ocr)
        wait(for: [ocrEnabled], timeout: 5)
        XCTAssertEqual(ocr.value as? String, "1")
        reveal(build); build.tap()
        XCTAssertTrue(app.buttons["Rebuild Index"].waitForExistence(timeout: 45), "The OCR index must finish within its bounded search")
        reveal(date, down: false)
        func checkSavedMatches() {
            XCTAssertTrue(date.waitForExistence(timeout: 5) && date.label.hasSuffix("3 files"), app.debugDescription)
            XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap(); search.typeText("INVOICE\n")
            for (filename, location) in expected.reversed() {
                let result = app.buttons["saved-search-result-/Projects/Search samples/" + filename]
                reveal(result)
                XCTAssertTrue(result.label.contains(location), result.label)
                XCTAssertTrue(result.label.localizedCaseInsensitiveContains("SEARCHABLE INVOICE"), result.label)
            }
        }
        checkSavedMatches()
        attachScreenshot("Saved PDF and OCR search results")
        let pdfResult = app.buttons["saved-search-result-/Projects/Search samples/Text sample.pdf"]
        reveal(pdfResult); pdfResult.tap()
        let indicator = app.staticTexts["PDF page indicator"]
        XCTAssertTrue(indicator.waitForExistence(timeout: 15), "A saved PDF result opens its current remote preview")
        let onMatchPage = expectation(for: NSPredicate(format: "label == %@", "Page 2 of 2"), evaluatedWith: indicator)
        wait(for: [onMatchPage], timeout: 10)
        closeRestoredSavedSearch(in: app, folder: "Search samples", query: "INVOICE",
                                 filename: "Text sample.pdf", location: "Page 2")
        let actions = app.buttons["Folder actions"]
        waitUntilHittable(actions)
        // Prove all three matches survive a fresh process, independent of the
        // in-memory snapshot that restored the query on Back.
        app.terminate(); app.launch()
        openSearchSamples(in: app)
        waitUntilHittable(actions); actions.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 5)); saved.tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        checkSavedMatches()
        reveal(delete, down: false); delete.tap()
        XCTAssertTrue(build.waitForExistence(timeout: 5))
        for (filename, _) in expected {
            XCTAssertFalse(app.buttons["saved-search-result-/Projects/Search samples/" + filename].exists)
        }
        let close = app.buttons["close"]
        if close.exists { close.tap() }
        let done = app.navigationBars["Saved Search Index"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5)); done.tap()
    }

    func testSourceSyntaxHighlightingAndMarkdownSource() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest()
        app.launchArguments = ["--demo"]
        app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        projects.tap()
        let example = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Example.swift,")).firstMatch
        XCTAssertTrue(example.waitForExistence(timeout: 10))
        revealFolderRow(example, in: app).tap()
        let highlighted = app.textViews["Bounded source text"]
        XCTAssertTrue(highlighted.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue((highlighted.value as? String ?? "").contains("// Keep remote files within reach. 東京 ✨"))
        XCTAssertTrue((highlighted.value as? String ?? "").contains("let fileLimit = 2_097_152"))
        attachScreenshot("Syntax highlighted Swift source")
        app.buttons["Document actions"].tap()
        app.buttons["Copy Source"].tap()
        app.buttons["Document actions"].tap()
        XCTAssertTrue(app.buttons["Source Copied"].waitForExistence(timeout: 5))
        // Dismiss the native menu before navigating back.
        dismissDocumentActions(in: app)
        app.navigationBars.buttons["Projects"].tap()
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Weekly review.md,")).firstMatch
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        revealFolderRow(report, in: app).tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15))
        app.buttons["Source"].tap()
        XCTAssertTrue(highlighted.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue((highlighted.value as? String ?? "").hasPrefix("# A little closer to home"))
        app.swipeUp()
        attachScreenshot("Syntax highlighted Markdown source")
        let originalSource = highlighted.value as? String
        XCUIDevice.shared.press(.home)
        waitForBackground(app)
        app.activate()
        XCTAssertTrue(highlighted.waitForExistence(timeout: 15))
        XCTAssertEqual(highlighted.value as? String, originalSource, "Foreground re-prepares the original source after releasing inactive parsed content")
        app.buttons["Rendered"].tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 5))
    }

    func testLargeFolderKeepsScrollPositionAfterOpeningFile() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest()
        app.launchArguments = ["--demo"]
        app.launch()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch.tap()
        let largeFolder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Thousand files,")).firstMatch
        XCTAssertTrue(largeFolder.waitForExistence(timeout: 10))
        largeFolder.tap()
        XCTAssertTrue(app.navigationBars["Thousand files"].waitForExistence(timeout: 10))
        for _ in 0..<5 { app.swipeUp() }
        // The list runs under the search field, so choose a row clear of it, once the swipes have settled.
        let search = app.searchFields.firstMatch
        sleep(2)
        let visibleReport = try XCTUnwrap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Report "))
            .allElementsBoundByIndex.first(where: { $0.isHittable && $0.frame.minY > search.frame.maxY + 8 }))
        let label = visibleReport.label
        visibleReport.tap()
        // The folder's own title menu has the same name as the Back button, so wait for the reader first.
        let reader = app.navigationBars[String(label.prefix { $0 != "," })]
        XCTAssertTrue(reader.waitForExistence(timeout: 15), app.debugDescription)
        app.navigationBars.buttons["Thousand files"].tap()
        let restored = app.buttons[label]
        XCTAssertTrue(restored.waitForExistence(timeout: 5) && restored.isHittable,
                      "Returning from a file should preserve the folder's scroll position")
        XCTAssertFalse(app.staticTexts["Updating…"].exists,
                       "Back navigation shows no status for a remembered listing")
    }

    func testLinkedFolderOpensInOneTapAndSortBySizeReordersFiles() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15)); projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        let linked = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Current reports,")).firstMatch
        let row = revealFolderRow(linked, in: app)
        XCTAssertTrue(row.label.contains("Link to folder"), row.label)
        attachScreenshot("Linked folder sorted with folders")
        row.tap()
        XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 10), "A resolved folder link opens without a lookup")
        app.navigationBars.buttons["Projects"].tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        let fileLink = revealFolderRow(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Latest report,")).firstMatch, in: app)
        XCTAssertTrue(fileLink.label.contains("Link to file"), fileLink.label)
        let broken = revealFolderRow(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Old notes,")).firstMatch, in: app)
        XCTAssertTrue(broken.label.contains("Broken link"), broken.label)
        attachScreenshot("File link and broken link")
        app.buttons["Folder actions"].tap()
        app.buttons["Sort By"].tap()
        app.buttons["Size"].tap()
        // Too large.md (3 MB) now leads the files, ahead of Archive.zip (805 KB), which sorts before it by name.
        let largest = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Too large.md,")).firstMatch
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Archive.zip,")).firstMatch
        // The list is scrolled down to Old notes; the largest file now sits near the top.
        revealFolderRow(largest, in: app, searchingDown: false)
        XCTAssertTrue(second.waitForExistence(timeout: 5) && largest.frame.minY < second.frame.minY, app.debugDescription)
        attachScreenshot("Folder sorted by size")
    }

    func testBrowseReadRefreshAndReturn() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest()
        app.launchArguments = ["--demo"]
        // Profiling attaches to a freshly launched process before XCTest drives the journey.
        // Normal test runs still own launch; only the explicit profiling harness reuses it.
        if ProcessInfo.processInfo.environment["REMOTEFILES_PROFILE_EXISTING_APP"] == "1" {
            app.activate()
        } else {
            app.launch()
        }

        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        projects.tap()
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Latest report")).firstMatch
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        revealFolderRow(report, in: app).tap()
        let rendered = app.scrollViews["Rendered Markdown document"]
        XCTAssertTrue(rendered.waitForExistence(timeout: 15))
        attachScreenshot("Physical reader")

        app.buttons["Source"].tap()
        XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 5))
        app.buttons["Rendered"].tap()
        XCTAssertTrue(rendered.waitForExistence(timeout: 5))
        app.buttons["Document actions"].tap()
        app.buttons["Refresh"].tap()
        XCTAssertTrue(rendered.waitForExistence(timeout: 10))
        app.navigationBars.buttons["Projects"].tap()
        XCTAssertTrue(report.waitForExistence(timeout: 5))
        attachScreenshot("Physical folder after back")
        app.navigationBars.buttons["RemoteFiles"].tap()
        XCTAssertTrue(projects.waitForExistence(timeout: 5))
    }

    func testNormalLaunchOffersUsableConnectionSetup() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest()
        app.launch()
        let add = app.buttons["Add Connection"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        XCTAssertTrue(add.isHittable)
        XCTAssertLessThan(add.frame.height, 150, "The setup action must not expand into an unreadable vertical capsule.")
        attachScreenshot("Physical normal Home")
        add.tap()
        XCTAssertTrue(app.textFields["Hostname or IP address"].waitForExistence(timeout: 5))
        app.expandAdvancedConnectionOptions()
        let jump = app.switches["Use Jump Host"]
        // XCTest can report this row as hittable while its switch is below the
        // screen. Reveal the whole row before tapping its trailing switch control.
        let safeViewport = app.frame.insetBy(dx: 0, dy: 44)
        for _ in 0..<5 {
            if jump.exists && jump.isHittable && safeViewport.contains(jump.frame) { break }
            app.swipeUp()
        }
        XCTAssertTrue(jump.exists && jump.isHittable && safeViewport.contains(jump.frame))
        pressSwitch(jump, name: "Jump Host")
        XCTAssertEqual(jump.value as? String, "1", "Enable routing before checking its fields")
        let hopHost = app.textFields["Jump hostname or IP address"]
        for _ in 0..<4 { if hopHost.exists && hopHost.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(hopHost.exists && hopHost.isHittable)
        let hopAccount = app.textFields["Jump account username"]
        for _ in 0..<4 { if hopAccount.exists && hopAccount.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(hopAccount.exists && hopAccount.isHittable)
        XCTAssertFalse(app.buttons["Save"].isEnabled, "An incomplete routed connection cannot be saved")
        attachScreenshot("Jump host connection setup")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 5))
    }

    func testImportRSAAndECDSAKeysShowsTheirAlgorithmsAndPublicKeys() throws {
        continueAfterFailure = false
        for fixture in try ImportedIdentityUIFixture.make() {
            // Fail before interacting with the app if this device generated an invalid fixture.
            let imported = try OpenSSHIdentityParser.parse(fixture.privateText, passphrase: nil)
            XCTAssertEqual(String(openSSHPublicKey: imported.key.nioPrivateKey.publicKey), fixture.publicKey)
            let app = XCUIApplication.underTest()
            app.launch()
            app.buttons["Settings"].tap()
            app.buttons["SSH Keys"].tap()
            app.buttons["Import Key"].tap()
            let name = app.textFields["Identity name"]
            XCTAssertTrue(name.waitForExistence(timeout: 5))
            name.tap(); name.typeText("UI test " + fixture.name)
            fixture.copyPrivateText(to: .general)
            // On a physical device the background UI-test runner can't write the general
            // pasteboard (PBErrorDomain 10/11), so the app would paste stale text and rightly
            // reject it. IdentitySecKeyFixtureTests covers these keys on the device instead.
            // Simulators allow the write and must still run the paste. (A runtime check:
            // the acceptance inventory parser rejects compile-time conditionals here.)
            let physicalDevice = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == nil
            if physicalDevice, UIPasteboard.general.string != fixture.privateText {
                app.terminate()
                throw XCTSkip("The UI-test runner can't write the clipboard on a physical device; key parsing is covered by IdentitySecKeyFixtureTests")
            }
            // XCTAssertEqual would disclose private text on failure.
            XCTAssertTrue(UIPasteboard.general.string == fixture.privateText, "Clipboard changed before native paste")
            defer { UIPasteboard.general.string = "" }
            let paste = app.buttons["Paste Private Key"]
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: paste)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed)
            paste.tap()
            XCTAssertTrue(app.staticTexts["Private key pasted"].waitForExistence(timeout: 5))
            XCTAssertTrue(UIPasteboard.general.string == fixture.privateText, "Clipboard changed during native paste")
            if fixture.name == "RSA" { attachScreenshot("Import RSA key with native paste control") }
            let save = app.buttons["Validate & Import"]
            for _ in 0..<3 where !save.isHittable { app.swipeUp() }
            save.tap()
            let algorithm = app.staticTexts["Algorithm, " + fixture.name]
            XCTAssertTrue(algorithm.waitForExistence(timeout: 10), app.debugDescription)
            let publicKey = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", fixture.algorithm + " AAAA")).firstMatch
            XCTAssertTrue(publicKey.exists, app.debugDescription)
            XCTAssertEqual(publicKey.label, fixture.publicKey)
            attachScreenshot("Imported " + fixture.name + " key details")
            let delete = app.buttons["Delete Identity"]
            for _ in 0..<6 where !delete.isHittable { app.swipeUp() }
            delete.tap()
            try XCTUnwrap(app.buttons.matching(identifier: "Delete Identity").allElementsBoundByIndex.last).tap()
            XCTAssertTrue(publicKey.waitForNonExistence(timeout: 10))
            app.terminate()
        }
    }

    func testKeyDetailsShowFingerprintAndPublicKeyWithoutAddedHyphens() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest()
        app.launch()
        app.buttons["Settings"].tap()
        app.buttons["SSH Keys"].tap()
        let generate = try XCTUnwrap(app.buttons.matching(identifier: "Generate Key").allElementsBoundByIndex.first(where: { $0.isHittable }))
        XCTAssertTrue(generate.isEnabled, "Key generation is unavailable; the app may still be in Demo")
        generate.tap()
        let name = app.textFields["Identity name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap(); name.typeText("UI test fingerprint wrap")
        try XCTUnwrap(app.buttons.matching(identifier: "Generate Key").allElementsBoundByIndex.first(where: { $0.isHittable })).tap()

        let fingerprintPrefix = "SHA-256 fingerprint, SHA256:"
        let fingerprint = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", fingerprintPrefix)).firstMatch
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 10), app.debugDescription)
        let digest = String(fingerprint.label.dropFirst(fingerprintPrefix.count))
        XCTAssertEqual(digest.count, 43, "Unpadded base64 SHA-256 digest: \(digest)")
        XCTAssertFalse(digest.contains("-"), "Fingerprint must not contain hyphens: \(digest)")
        XCTAssertGreaterThan(fingerprint.frame.height, 20, "The fingerprint should wrap at this width, exercising the line break")
        let publicKey = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "ssh-ed25519 AAAA")).firstMatch
        XCTAssertTrue(publicKey.exists, app.debugDescription)
        let blob = publicKey.label.split(separator: " ")[1]
        XCTAssertFalse(blob.contains("-"), "Public key data must not contain hyphens: \(blob)")
        attachScreenshot("Key details with wrapped fingerprint")

        let delete = app.buttons["Delete Identity"]
        for _ in 0..<5 where !delete.isHittable { app.swipeUp() }
        delete.tap()
        let confirm = app.buttons.matching(identifier: "Delete Identity").allElementsBoundByIndex.last
        try XCTUnwrap(confirm).tap()
        XCTAssertTrue(fingerprint.waitForNonExistence(timeout: 10), "The test identity must be removed")
    }

    func testRelativeDocumentNavigationKeepsBackReadingPosition() throws {
        continueAfterFailure = false
        let app = launchDemoReader(filename: "Navigation guide.md")
        let rendered = app.scrollViews["Rendered Markdown document"]
        let nested = try revealDocumentLink("Open nested note", in: app, scroll: rendered)
        let before = nested.frame
        let marker = app.staticTexts["Navigation return marker"]
        XCTAssertTrue(marker.isHittable, "The return marker should be on screen beside the selected link")
        let markerY = marker.frame.minY
        nested.tap()
        XCTAssertTrue(app.navigationBars["Linked notes.md"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Linked note marker"].waitForExistence(timeout: 10))

        // Exercise the actual native Back button, not another link to a new copy of the guide.
        let back = app.navigationBars.buttons["Navigation guide.md"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), app.debugDescription)
        back.tap()
        XCTAssertTrue(app.navigationBars["Navigation guide.md"].waitForExistence(timeout: 5))
        let restored = documentLink("Open nested note", in: rendered)
        XCTAssertTrue(restored.waitForExistence(timeout: 5) && restored.isHittable,
                      "Back should return to the selected link without scrolling from the top")
        XCTAssertEqual(restored.frame.minY, before.minY, accuracy: 4,
                       "Back should preserve the link's vertical reading position")
        XCTAssertTrue(marker.isHittable)
        XCTAssertEqual(marker.frame.minY, markerY, accuracy: 4)
        XCTAssertFalse(app.staticTexts["Updating…"].exists,
                       "Returning to an unchanged reader should not refetch it")
        attachScreenshot("Relative document native Back position")

        // The nested document may reach its parent within the connection's starting folder.
        restored.tap()
        XCTAssertTrue(app.navigationBars["Linked notes.md"].waitForExistence(timeout: 10))
        let parent = try revealDocumentLink("Open parent guide", in: app,
                                            scroll: app.scrollViews["Rendered Markdown document"])
        parent.tap()
        XCTAssertTrue(app.navigationBars["Navigation guide.md"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Navigation guide"].waitForExistence(timeout: 10))
    }

    func testRelativeDocumentErrorsKeepCurrentReaderAndExplainRecovery() throws {
        continueAfterFailure = false
        let app = launchDemoReader(filename: "Navigation guide.md")
        let scroll = app.scrollViews["Rendered Markdown document"]
        for (label, explanation) in [
            ("Missing heading", "could not be found"),
            ("Missing file", "could not be found"),
            ("Outside starting folder", "leaves the connection’s starting folder"),
            ("Unsupported archive", "isn’t a supported document, image, or PDF")
        ] {
            let link = try revealDocumentLink(label, in: app, scroll: scroll)
            link.tap()
            let alert = app.alerts["Couldn’t open link"]
            XCTAssertTrue(alert.waitForExistence(timeout: 10), "Expected an actionable error for \(label).\n" + app.debugDescription)
            XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", explanation)).firstMatch.exists,
                          "The link error should explain how to recover: \(label)")
            alert.buttons["OK"].tap()
            XCTAssertTrue(app.navigationBars["Navigation guide.md"].exists)
            XCTAssertTrue(documentLink(label, in: scroll).isHittable,
                          "Dismissing the error should retain the current document and reading position")
        }
        attachScreenshot("Relative document errors retain reader")
    }

    func testOriginalExportSystemPickerCancellationKeepsReaderUsable() throws {
        continueAfterFailure = false
        let app = launchDemoReader(filename: "Example.swift", markdown: false)
        let export = app.buttons["Save Original to Files"]
        XCTAssertTrue(export.waitForExistence(timeout: 5) && export.isEnabled)
        for _ in 0..<2 {
            export.tap()
            XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 45),
                          "The original should prepare and open the system Save to Files picker.\n" + app.debugDescription)
            attachScreenshot("Original file native Save to Files picker")
            cancelOriginalExport(in: app)
            XCTAssertTrue(app.navigationBars["Example.swift"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.textViews["Bounded source text"].exists)
            let ready = expectation(for: NSPredicate(format: "exists == true AND enabled == true"), evaluatedWith: export)
            wait(for: [ready], timeout: 5)
        }
        app.buttons["Document actions"].tap()
        XCTAssertTrue(app.buttons["Copy Source"].waitForExistence(timeout: 5),
                      "Cancelling export should leave the reader's existing actions usable")
    }

    private func cancelOriginalExport(in app: XCUIApplication) {
        let cancel = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Cancel")).firstMatch
        if cancel.exists && cancel.isHittable {
            cancel.tap()
        } else {
            // This Files version retains a hidden Cancel accessibility element.
            // Dismiss the real native page sheet through its header gesture.
            let header = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
            XCTAssertTrue(header.waitForExistence(timeout: 5))
            let start = header.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.25))
            let end = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.8))
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        let gone = expectation(for: NSPredicate(format: "exists == false"),
                               evaluatedWith: app.buttons["Save"])
        wait(for: [gone], timeout: 10)
    }

    private func dismissDocumentActions(in app: XCUIApplication) {
        // The trailing-anchored native menu can cover the title and screen centre.
        // Its left margin remains outside the menu; assert dismissal before proceeding.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
        let dismissed = NSPredicate(format: "exists == false")
        // The menu's closing animation can outlast the tap's idle wait.
        wait(for: [expectation(for: dismissed, evaluatedWith: app.buttons["Source Copied"]),
                   expectation(for: dismissed, evaluatedWith: app.buttons["Copy Source"])], timeout: 10)
    }

    private func launchDemoSearchSamples() -> XCUIApplication {
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        openSearchSamples(in: app)
        return app
    }

    private func openSearchSamples(in app: XCUIApplication) {
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        waitUntilHittable(projects); projects.tap()
        let samples = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Search samples, Folder")).firstMatch
        revealFolderRow(samples, in: app).tap()
        XCTAssertTrue(app.navigationBars["Search samples"].waitForExistence(timeout: 10))
    }

    private func launchDemoReader(filename: String, markdown: Bool = true) -> XCUIApplication {
        let app = XCUIApplication.underTest()
        app.launchArguments = ["--demo"]
        app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        projects.tap()
        XCTAssertTrue(app.navigationBars["Projects"].waitForExistence(timeout: 10))
        let file = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", filename + ",")).firstMatch
        revealFolderRow(file, in: app).tap()
        XCTAssertTrue(app.navigationBars[filename].waitForExistence(timeout: 10))
        XCTAssertTrue((markdown ? app.scrollViews["Rendered Markdown document"] : app.textViews["Bounded source text"]).waitForExistence(timeout: 15))
        return app
    }

    /// List virtualizes off-screen rows, so existence is checked while revealing. XCTest also
    /// reports a row under the bottom search bar as hittable while the bar takes its tap, so
    /// drag in short, momentum-free steps until the whole row lies inside the list and above it.
    /// The home indicator's strip takes taps the same way on iOS 27.0: the folder's `safeAreaBar`
    /// wrappers end at the bottom safe area, so a tap below it never reaches the row. The last
    /// row can only scroll to that edge, so the row's centre, where XCTest taps, must lie at
    /// least 44 points above the window's bottom, clear of the iPhone's 34-point and the iPad's
    /// 20-point strip.
    @discardableResult
    private func revealFolderRow(_ row: XCUIElement, in app: XCUIApplication,
                                 searchingDown: Bool = true, keepingNearCentre: Bool = false) -> XCUIElement {
        // iPad keeps a separate sidebar list and puts search above the folder. Scroll
        // the folder's own viewport; only a bottom search bar obscures its lower rows.
        let list = app.collectionViews.matching(NSPredicate(format: "identifier != %@", "workspace-library")).firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 10), app.debugDescription)
        for _ in 0..<16 {
            let search = app.searchFields.firstMatch
            let bottomSearch = search.exists && search.frame.minY > list.frame.midY
            let clearOfHomeIndicator = app.windows.firstMatch.frame.maxY - 44
            var top = search.exists && !bottomSearch ? max(list.frame.minY, search.frame.maxY) : list.frame.minY
            var bottom = bottomSearch ? min(list.frame.maxY, search.frame.minY - 16) : list.frame.maxY
            if keepingNearCentre {
                let inset = (bottom - top) / 4
                top += inset; bottom -= inset
            }
            if row.exists, row.isHittable, row.frame.minY >= top, row.frame.maxY <= bottom,
               row.frame.midY <= clearOfHomeIndicator { return row }
            let down = row.exists ? row.frame.maxY > bottom || row.frame.midY > clearOfHomeIndicator : searchingDown
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.65 : 0.35))
            let to = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.35 : 0.65))
            from.press(forDuration: 0.05, thenDragTo: to)
        }
        XCTFail("Could not reveal folder row clear of the bars.\n" + app.debugDescription)
        return row
    }

    private func documentLink(_ label: String, in reader: XCUIElement) -> XCUIElement {
        // Offline readers are presented above the library. App-wide queries also
        // traverse that underlying hierarchy and can exhaust XCTest's query timeout.
        let link = reader.links[label].firstMatch
        if link.exists { return link }
        // Native attributed Text may expose a single-link paragraph as static text.
        return reader.staticTexts[label].firstMatch
    }

    private func revealDocumentLink(_ label: String, in app: XCUIApplication,
                                    scroll: XCUIElement) throws -> XCUIElement {
        XCTAssertTrue(scroll.waitForExistence(timeout: 10))
        for _ in 0..<24 {
            let link = documentLink(label, in: scroll)
            // XCTest can report links under the Home indicator as hittable.
            // Tap only after the whole link lies within the reading viewport.
            let safeViewport = scroll.frame.insetBy(dx: 0, dy: 44)
            if link.exists && link.isHittable && safeViewport.contains(link.frame) { return link }
            scroll.swipeUp(velocity: .fast)
        }
        let link = documentLink(label, in: scroll)
        XCTAssertTrue(link.exists && link.isHittable, "Could not reach the Demo link: \(label).\n" + app.debugDescription)
        return link
    }

    private func waitForBackground(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        // Use native application-state observation, then validate the final state.
        // A fast suspension can skip the transient running-background state, so look for either
        // state each second. On a loaded hosted runner the Home screen was showing and the app was
        // still reported in the foreground five seconds after Home, so allow 30
        // (docs/CI_HISTORY.md, 20 November 2026).
        let start = Date(), deadline = start.addingTimeInterval(30)
        var state = app.state
        while state != .runningBackground && state != .runningBackgroundSuspended && Date() < deadline {
            _ = app.wait(for: .runningBackground, timeout: 1)
            state = app.state
        }
        print("BACKGROUND state \(state.rawValue) after \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        XCTAssertTrue(state == .runningBackground || state == .runningBackgroundSuspended,
                      "Expected a live background app, got \(state)", file: file, line: line)
    }

    /// SwiftUI exposes the entire labelled row as the switch, so this aims for its actual thumb. A
    /// switch acts only if a 10 ms timer fires between touch-down and touch-up, and it can't while
    /// the main thread is too busy to handle them apart. Holding gives it half a second, and a press
    /// that still does nothing is repeated and logged. The binding sets the value at once, so ten
    /// seconds without it means the press did nothing and a repeat can't undo it. The caller still
    /// asserts the value. See "Switch presses" in docs/CI_HISTORY.md.
    private func pressSwitch(_ row: XCUIElement, name: String) {
        let before = row.value as? String
        let thumb = row.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        for attempt in 1...3 {
            thumb.press(forDuration: 0.5)
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in (row.value as? String) != before }, object: nil)
            if XCTWaiter.wait(for: [changed], timeout: 10) == .completed { return }
            print("UI SWITCH \(name) ignored press \(attempt)")
        }
    }

    private func waitUntilHittable(_ element: XCUIElement, _ message: String = "", timeout: TimeInterval = 15) {
        // XCTest can expose launch-time elements before their window has geometry.
        // Asking for hittability at an infinite/empty frame throws instead of waiting.
        let hittable = expectation(for: NSPredicate { _, _ in
            guard element.exists else { return false }
            let frame = element.frame
            guard frame.origin.x.isFinite, frame.origin.y.isFinite,
                  frame.width.isFinite, frame.height.isFinite,
                  frame.width > 0, frame.height > 0 else { return false }
            return element.isHittable
        }, evaluatedWith: element)
        hittable.expectationDescription = message.isEmpty ? element.description : message
        wait(for: [hittable], timeout: timeout)
    }
    /// A narrow workspace, such as an unfolded iPhone Duo, closes its library and folder overlays
    /// after a selection. Each sidebar button tap brings back one more column.
    private func revealWorkspaceColumn(containing element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<2 {
            if element.waitForExistence(timeout: 2), element.isHittable { return }
            let toggle = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label IN %@", "ToggleSidebar", ["Show Sidebar", "Hide Sidebar"]))
                .allElementsBoundByIndex.first { $0.isHittable }
            XCTAssertNotNil(toggle, app.debugDescription); toggle?.tap()
        }
        waitUntilHittable(element)
    }
    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

// Explicitly opted-in hardware acceptance; never changes saved connections in ordinary runs.
/// Renaming, moving, deleting and editing in Demo, whose sample server keeps changes for one run of the app.
@MainActor
final class FileManagementUITests: XCTestCase {
    private func launch(_ arguments: [String] = ["--demo"]) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = arguments; app.launch()
        let projects = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 20), app.debugDescription); projects.tap()
        XCTAssertTrue(row("Example.swift", in: app).waitForExistence(timeout: 15), app.debugDescription)
        return app
    }
    /// On an iPad, a landscape window as wide as the screen, so that it shows the workspace. The
    /// simulator keeps a window's size between launches, so the window is widened at the start and
    /// again at the end, before the device turns back to portrait.
    private func launchInAWideWindow() -> XCUIApplication {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return launch() }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch()
        resizeWindow(of: app, toWidthFraction: 1)
        addTeardownBlock { @MainActor in
            self.resizeWindow(of: app, toWidthFraction: 1)
            XCUIDevice.shared.orientation = .portrait
        }
        return app
    }
    /// Full Screen is a button at the leading end of a regular-width reader bar, and in Document
    /// actions where the bar is compact. In these journeys the workspace stands for regular width:
    /// both need it, and none of them rotates a phone (a landscape Pro Max is regular-width without
    /// the workspace).
    private func enterReaderFullScreen(in app: XCUIApplication, checkingPlacement: Bool = false) {
        let inBar = app.navigationBars.buttons["reader-full-screen"]
        if app.otherElements["workspace-reader"].firstMatch.exists {
            XCTAssertTrue(inBar.waitForExistence(timeout: 5), "a wide reader bar has its own Full Screen: " + app.debugDescription)
            if checkingPlacement {
                let bar = app.navigationBars.containing(.button, identifier: "reader-full-screen").firstMatch
                XCTAssertLessThan(inBar.frame.midX, bar.frame.midX, "at the leading end: " + app.debugDescription)
                app.buttons["Document actions"].tap()
                let refresh = app.buttons["Refresh"]
                XCTAssertTrue(refresh.waitForExistence(timeout: 5), app.debugDescription)
                XCTAssertEqual(app.buttons.matching(identifier: "reader-full-screen").count, 1,
                               "and not in Document actions as well: " + app.debugDescription)
                refresh.tap()
                XCTAssertTrue(inBar.waitForExistence(timeout: 10), app.debugDescription)
            }
            inBar.tap()
        } else {
            XCTAssertFalse(inBar.exists, "a compact bar keeps Full Screen in Document actions: " + app.debugDescription)
            app.buttons["Document actions"].tap()
            let item = app.buttons["reader-full-screen"]
            XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription); item.tap()
        }
    }
    /// Drags a windowed iPad app's resize handle, at the window's bottom trailing corner, until the
    /// window takes `fraction` of the screen's width.
    private func resizeWindow(of app: XCUIApplication, toWidthFraction fraction: CGFloat) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // SpringBoard reports its frame upright even in landscape, while the window's is in landscape points.
        let sides = springboard.frame.size, window = app.windows.firstMatch.frame
        let screenWidth = XCUIDevice.shared.orientation.isLandscape ? max(sides.width, sides.height) : min(sides.width, sides.height)
        let width = min(screenWidth * fraction, screenWidth - window.minX)
        guard abs(window.width - width) > 20 else { return }
        let origin = springboard.coordinate(withNormalizedOffset: .zero)
        let handle = origin.withOffset(CGVector(dx: window.maxX - 6, dy: window.maxY - 6))
        handle.press(forDuration: 0.5, thenDragTo: origin.withOffset(CGVector(dx: window.minX + width - 6, dy: window.maxY - 6)))
    }
    private func row(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
    }
    /// Opens the sample source file's editor. Unsaved changes an earlier run left on the device are
    /// discarded unless `restoring`, so that each journey starts from the file itself.
    @discardableResult private func edit(in app: XCUIApplication, restoring: Bool = false) -> XCUIElement {
        let edit = app.buttons["reader-edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 15), app.debugDescription); edit.tap()
        let text = app.textViews["document-editor-text"]
        let restore = app.alerts["Restore unsaved changes?"]
        if restoring {
            XCTAssertTrue(restore.waitForExistence(timeout: 10), app.debugDescription)
            restore.buttons["Restore"].firstMatch.tap()
        } else if !text.waitForExistence(timeout: 3), restore.exists {
            restore.buttons["Discard"].firstMatch.tap()
        }
        XCTAssertTrue(text.waitForExistence(timeout: 10), app.debugDescription)
        return text
    }
    /// A row's menu, opened where the row is on screen. Rows used here are in the folder's first screenful.
    private func choose(_ action: String, for name: String, in app: XCUIApplication) {
        let target = row(name, in: app)
        XCTAssertTrue(target.waitForExistence(timeout: 10), app.debugDescription)
        target.press(forDuration: 1.0)
        let item = app.buttons[action]
        XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription); item.tap()
    }

    func testEditorOptionsSaveACopyAndKeepTheOriginalOpen() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        let text = edit(in: app)
        let options = app.buttons["editor-options"]
        XCTAssertTrue(options.waitForExistence(timeout: 5), app.debugDescription)
        options.tap()
        let copy = app.buttons["Save a Copy…"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), app.debugDescription)
        copy.tap()
        let prompt = app.alerts["Save a Copy"]
        XCTAssertTrue(prompt.textFields.firstMatch.waitForExistence(timeout: 5))
        prompt.textFields.firstMatch.typeText("Example copy.swift")
        prompt.buttons["Save Copy"].tap()
        XCTAssertTrue(prompt.buttons["OK"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(prompt.staticTexts.matching(NSPredicate(format: "label CONTAINS 'still editing the original'")).firstMatch.exists,
                      app.debugDescription)
        prompt.buttons["OK"].tap()
        XCTAssertTrue(text.exists)
        app.buttons["editor-close"].tap()
        XCTAssertTrue(app.navigationBars["Example.swift"].waitForExistence(timeout: 10))
        app.navigationBars.buttons["Projects"].tap()
        XCTAssertTrue(row("Example copy.swift", in: app).waitForExistence(timeout: 10), app.debugDescription)
    }

    func testEditingATextFileSavesItAndTheReaderShowsWhatWasSaved() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        let text = edit(in: app)
        let save = app.buttons["editor-save"]
        XCTAssertFalse(save.isEnabled, "nothing to save before anything is typed")
        text.tap()
        text.typeText("// edited in the app ")
        XCTAssertTrue(save.isEnabled)
        XCTAssertTrue(app.staticTexts["Edited"].waitForExistence(timeout: 5), app.debugDescription)

        // Leaving with unsaved changes asks first, and turning the question away changes nothing.
        app.buttons["editor-close"].tap()
        XCTAssertTrue(app.buttons["Discard Changes"].waitForExistence(timeout: 5), app.debugDescription)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        XCTAssertTrue(app.buttons["Discard Changes"].waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue((text.value as? String)?.contains("// edited in the app") == true)

        save.tap()
        XCTAssertTrue(app.staticTexts["Saved"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(save.isEnabled)
        // Nothing unsaved now, so Close closes.
        app.buttons["editor-close"].tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), app.debugDescription)
        let source = app.textViews["Bounded source text"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 10), app.debugDescription)
        let shown = expectation(for: NSPredicate(format: "value CONTAINS %@", "// edited in the app"), evaluatedWith: source)
        wait(for: [shown], timeout: 10)
        // And the folder shows the file as it is now.
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(row("Example.swift", in: app).waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(row("Example.swift", in: app).label.contains("473 bytes"), row("Example.swift", in: app).label)
    }

    /// ⇧⌘E opens the editor from the reader, and ⌘S saves whether the text has the keyboard or not.
    /// ⇧⌘E is the first chord after launch, and SpringBoard registers neither, so both reach the app.
    /// Plain ⌘E is the system's Use Selection for Find, which UIKit keeps from the app's own commands.
    func testAHardwareKeyboardOpensTheEditorAndSavesWithAndWithoutTheTextHavingTheKeyboard() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        XCTAssertTrue(app.buttons["reader-edit"].waitForExistence(timeout: 15), app.debugDescription)
        app.typeKey("e", modifierFlags: [.command, .shift])
        let text = app.textViews["document-editor-text"], restore = app.alerts["Restore unsaved changes?"]
        if !text.waitForExistence(timeout: 5), restore.exists { restore.buttons["Discard"].firstMatch.tap() }
        XCTAssertTrue(text.waitForExistence(timeout: 10), "⇧⌘E opens the editor: " + app.debugDescription)

        let save = app.buttons["editor-save"]
        text.tap()
        text.typeText("// one ")
        XCTAssertTrue(app.staticTexts["Edited"].waitForExistence(timeout: 5), app.debugDescription)
        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Saved"].waitForExistence(timeout: 10), "⌘S saves while typing: " + app.debugDescription)
        XCTAssertFalse(save.isEnabled)

        text.typeText("// two ")
        XCTAssertTrue(app.staticTexts["Edited"].waitForExistence(timeout: 5), app.debugDescription)
        let hide = app.buttons["Hide Keyboard"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5), app.debugDescription); hide.tap()
        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Saved"].waitForExistence(timeout: 10), "⌘S saves with the keyboard put away: " + app.debugDescription)
        XCTAssertFalse(save.isEnabled)
        XCTAssertTrue((text.value as? String)?.contains("// one // two") == true, text.value as? String ?? "no text")
    }

    func testDiscardingLeavesTheFileAsItWas() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        let text = edit(in: app)
        text.tap()
        text.typeText("DISCARDED ")
        app.buttons["editor-close"].tap()
        let discard = app.buttons["Discard Changes"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5), app.debugDescription); discard.tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), app.debugDescription)
        let source = app.textViews["Bounded source text"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse((source.value as? String)?.contains("DISCARDED") == true)
        // Nothing was kept to restore either: Edit opens straight into the file.
        app.buttons["reader-edit"].tap()
        XCTAssertTrue(text.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.alerts["Restore unsaved changes?"].exists)
        XCTAssertFalse((text.value as? String)?.contains("DISCARDED") == true)
    }

    func testUnsavedChangesSurviveTheAppBeingEnded() throws {
        var app = launch()
        row("Example.swift", in: app).tap()
        var text = edit(in: app)
        text.tap()
        text.typeText("KEPT-DRAFT ")
        // Kept a moment after typing pauses; then the app is ended without warning.
        sleep(4)
        app.terminate()

        app = launch()
        row("Example.swift", in: app).tap()
        text = edit(in: app, restoring: true)
        XCTAssertTrue((text.value as? String)?.contains("KEPT-DRAFT") == true, app.debugDescription)
        XCTAssertTrue(app.buttons["editor-save"].isEnabled, "restored changes are still unsaved")
        // Discarding them now removes what was kept.
        app.buttons["editor-close"].tap()
        XCTAssertTrue(app.buttons["Discard Changes"].waitForExistence(timeout: 5), app.debugDescription); app.buttons["Discard Changes"].tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), app.debugDescription)
        app.buttons["reader-edit"].tap()
        XCTAssertTrue(text.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.alerts["Restore unsaved changes?"].exists)
    }

    func testRenamingAFileShowsItUnderItsNewName() throws {
        let app = launch()
        choose("Rename…", for: "Example.swift", in: app)
        let field = app.textFields["rename-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        let rename = app.alerts.buttons["Rename"].firstMatch
        XCTAssertFalse(rename.isEnabled, "the name it already has is not a rename")
        // The name without its extension is selected, so typing replaces it and keeps ".swift".
        field.typeText("Example renamed")
        XCTAssertEqual(field.value as? String, "Example renamed.swift")
        rename.tap()
        XCTAssertTrue(row("Example renamed.swift", in: app).waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(row("Example.swift", in: app).exists)
        XCTAssertTrue(app.staticTexts["Renamed to “Example renamed.swift”"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testTheEditorsKeyRowTypesAndFindIsReachableWithTheKeyboardAway() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        let text = edit(in: app)
        // Find is in the bar at the top, so it can be reached before the keyboard is ever up.
        let find = app.buttons["editor-find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5), app.debugDescription)
        text.tap()
        // The row above the keyboard types the punctuation the keyboard keeps two pages away.
        let hash = app.buttons["#"]
        XCTAssertTrue(hash.waitForExistence(timeout: 10), app.debugDescription); hash.tap()
        XCTAssertTrue((text.value as? String)?.contains("#") == true, app.debugDescription)
        XCTAssertTrue(app.buttons["editor-save"].isEnabled, "a key on the row is an edit like any other")
        app.buttons["Undo"].firstMatch.tap()
        XCTAssertFalse((text.value as? String)?.contains("#") == true)
        app.buttons["Hide Keyboard"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), app.debugDescription)
        find.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "Find opens its own field: \(app.debugDescription)")
        app.typeText("Workspace")
        // The system's own Find: the name is in the file four times, in either case.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "of 4", "of 4"))
            .firstMatch.waitForExistence(timeout: 10), app.debugDescription)
    }

    /// Opens the editor with whatever opens it, discarding unsaved changes an earlier run left.
    private func waitForEditor(in app: XCUIApplication) -> XCUIElement {
        let text = app.textViews["document-editor-text"], restore = app.alerts["Restore unsaved changes?"]
        if !text.waitForExistence(timeout: 5), restore.exists { restore.buttons["Discard"].firstMatch.tap() }
        XCTAssertTrue(text.waitForExistence(timeout: 10), app.debugDescription)
        return text
    }

    /// Full Screen leaves only the text, in the reader and in the editor opened from it: the editor
    /// keeps Save, and leaving full screen in one leaves it in both.
    func testFullScreenShowsOnlyTheTextWhileReadingAndEditing() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        let edit = app.buttons["reader-edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 15), app.debugDescription)
        enterReaderFullScreen(in: app, checkingPlacement: true)
        let exit = app.buttons["reader-exit-full-screen"]
        XCTAssertTrue(exit.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(edit.waitForNonExistence(timeout: 5), "the navigation bar goes: " + app.debugDescription)
        XCTAssertFalse(app.buttons["Document actions"].exists)
        XCTAssertFalse(app.buttons["Find in Document"].exists, "and so does the bottom bar")
        XCTAssertTrue(app.textViews["Bounded source text"].firstMatch.exists, app.debugDescription)
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Full-screen reader"; capture.lifetime = .keepAlways; add(capture)

        // Edit from full screen opens the editor full screen too, with Save beside Exit.
        app.buttons["full-screen-edit"].tap()
        let text = waitForEditor(in: app)
        XCTAssertFalse(app.buttons["editor-close"].exists, app.debugDescription)
        let save = app.buttons["full-screen-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(save.isEnabled, "nothing to save before anything is typed")
        text.tap()
        text.typeText("// full screen ")
        XCTAssertTrue(save.isEnabled)
        let editing = XCTAttachment(screenshot: app.screenshot()); editing.name = "Full-screen editor"; editing.lifetime = .keepAlways; add(editing)
        save.tap()
        let saved = expectation(for: NSPredicate(format: "exists == true AND enabled == false"), evaluatedWith: save)
        wait(for: [saved], timeout: 10)

        let editorExit = app.buttons["editor-exit-full-screen"]
        editorExit.tap()
        XCTAssertTrue(app.buttons["editor-close"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Saved"].exists, app.debugDescription)
        XCTAssertFalse(editorExit.exists)
        app.buttons["editor-close"].tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "the reader left full screen with the editor: " + app.debugDescription)
        XCTAssertFalse(exit.exists)
        let source = app.textViews["Bounded source text"].firstMatch
        let shown = expectation(for: NSPredicate(format: "value CONTAINS %@", "// full screen"), evaluatedWith: source)
        wait(for: [shown], timeout: 10)
    }

    /// ⌃⌘F goes into and out of full screen in the reader and in the editor, and ⌘S still saves there.
    func testControlCommandFTogglesFullScreenInTheReaderAndTheEditor() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        let edit = app.buttons["reader-edit"], exit = app.buttons["reader-exit-full-screen"]
        XCTAssertTrue(edit.waitForExistence(timeout: 15), app.debugDescription)
        // The first chord after launch can reach SpringBoard before the app has registered its own;
        // ⌘R only refreshes the document.
        app.typeKey("r", modifierFlags: .command)
        app.typeKey("f", modifierFlags: [.command, .control])
        XCTAssertTrue(exit.waitForExistence(timeout: 5), "⌃⌘F enters full screen: " + app.debugDescription)
        XCTAssertTrue(edit.waitForNonExistence(timeout: 5), app.debugDescription)
        // Find still opens, above the text, and leaves the full-screen controls reachable. This ⌘F is
        // the third chord after launch, which SpringBoard can still take.
        let query = app.descendants(matching: .any).matching(identifier: "reader-find-query").firstMatch
        XCTAssertTrue(app.openFindWithShortcut(expecting: query), "⌘F opens Find in full screen: " + app.debugDescription)
        XCTAssertTrue(exit.isHittable, app.debugDescription)
        let finding = XCTAttachment(screenshot: app.screenshot()); finding.name = "Find in a full-screen reader"; finding.lifetime = .keepAlways; add(finding)
        app.buttons["Done"].tap()
        XCTAssertTrue(query.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(exit.exists, "closing Find stays in full screen")
        app.typeKey("f", modifierFlags: [.command, .control])
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "⌃⌘F leaves it: " + app.debugDescription)
        XCTAssertFalse(exit.exists)

        app.typeKey("f", modifierFlags: [.command, .control])
        XCTAssertTrue(exit.waitForExistence(timeout: 5), app.debugDescription)
        app.typeKey("e", modifierFlags: [.command, .shift])
        let text = waitForEditor(in: app)
        let save = app.buttons["full-screen-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5), "the editor opens full screen: " + app.debugDescription)
        text.tap()
        text.typeText("// keys ")
        XCTAssertTrue(save.isEnabled)
        app.typeKey("s", modifierFlags: .command)
        let saved = expectation(for: NSPredicate(format: "exists == true AND enabled == false"), evaluatedWith: save)
        wait(for: [saved], timeout: 10)
        app.typeKey("f", modifierFlags: [.command, .control])
        let editorExit = app.buttons["editor-exit-full-screen"]
        XCTAssertTrue(app.buttons["editor-close"].waitForExistence(timeout: 5), "⌃⌘F leaves it in the editor: " + app.debugDescription)
        XCTAssertFalse(editorExit.exists)
        app.typeKey("f", modifierFlags: [.command, .control])
        XCTAssertTrue(editorExit.waitForExistence(timeout: 5), "and goes back in: " + app.debugDescription)
        XCTAssertFalse(app.buttons["editor-close"].exists)

        // ⌘S saves in full screen with the keyboard put away, too.
        text.tap()
        text.typeText("// away ")
        XCTAssertTrue(save.isEnabled)
        let hide = app.buttons["Hide Keyboard"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5), app.debugDescription); hide.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), app.debugDescription)
        app.typeKey("s", modifierFlags: .command)
        wait(for: [expectation(for: NSPredicate(format: "exists == true AND enabled == false"), evaluatedWith: save)], timeout: 10)
    }

    /// Saving a text file empty keeps the editor full screen: the reader beneath shows an empty file,
    /// which is still text.
    func testSavingAFileEmptyInFullScreenStaysFullScreen() throws {
        let app = launch()
        row("Example.swift", in: app).tap()
        let text = edit(in: app)
        app.buttons["editor-full-screen"].tap()
        let exit = app.buttons["editor-exit-full-screen"], save = app.buttons["full-screen-save"]
        XCTAssertTrue(exit.waitForExistence(timeout: 5), app.debugDescription)
        // Below the last line, so the caret is at the end; then delete every character.
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        let length = ((text.value as? String) ?? "").count
        XCTAssertGreaterThan(length, 0)
        text.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: length + 20))
        // A starved runner can still be applying the deletions: saving then saves part of the text,
        // and the rest leaves the file unsaved again (CI, 9 December 2026).
        let emptied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in ((text.value as? String) ?? "").isEmpty }, object: nil)
        wait(for: [emptied], timeout: 10)
        XCTAssertTrue(save.isEnabled, app.debugDescription)
        save.tap()
        wait(for: [expectation(for: NSPredicate(format: "exists == true AND enabled == false"), evaluatedWith: save)], timeout: 10)
        // Give the reader beneath time to show what was saved.
        XCTAssertFalse(app.buttons["editor-close"].waitForExistence(timeout: 3), "still full screen: " + app.debugDescription)
        XCTAssertTrue(exit.exists, app.debugDescription)
        exit.tap()
        app.buttons["editor-close"].tap()
        XCTAssertTrue(app.staticTexts["This file is empty"].waitForExistence(timeout: 10), app.debugDescription)
        // The empty file is still text, so it can be read and edited full screen.
        enterReaderFullScreen(in: app)
        XCTAssertTrue(app.buttons["reader-exit-full-screen"].waitForExistence(timeout: 5), app.debugDescription)
    }

    /// In the workspace (a landscape iPad) full screen closes the library and folder columns and leaving
    /// brings both back. Where the reader is pushed over its folder (an iPhone) leaving keeps the way back.
    func testTheEditorKeepsWhatWasTypedWhileTheWindowIsResized() throws {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let app = launchInAWideWindow()
        row("Example.swift", in: app).tap()
        if isPad { XCTAssertTrue(app.otherElements["workspace-reader"].firstMatch.waitForExistence(timeout: 15), app.debugDescription) }
        let text = edit(in: app)
        text.tap()
        text.typeText("// typed before a resize ")
        let save = app.buttons["editor-save"]
        XCTAssertTrue(save.isEnabled, app.debugDescription)
        if isPad {
            // Narrowing the window past the workspace builds the reader again in a stack, and widening
            // it builds the workspace again; the editor stays open over both, with what was typed. The
            // keyboard spans the screen, over a narrow window's resize handle, so it is put away first.
            app.buttons["Hide Keyboard"].tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), app.debugDescription)
            for fraction: CGFloat in [0.35, 1] {
                resizeWindow(of: app, toWidthFraction: fraction)
                let width = app.windows.firstMatch.frame.width
                XCTAssertTrue(fraction < 1 ? width < 500 : width > 900, "the window was resized: \(width)")
                XCTAssertTrue(text.waitForExistence(timeout: 10), "the editor is still open: " + app.debugDescription)
                XCTAssertTrue((text.value as? String)?.contains("// typed before a resize") == true, "with what was typed: " + app.debugDescription)
                XCTAssertTrue(save.isEnabled, "and still to save: " + app.debugDescription)
            }
        }
        save.tap()
        XCTAssertTrue(app.staticTexts["Saved"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["editor-close"].tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), app.debugDescription)
        // The reader in front, built again by the resizes, shows what was saved.
        let source = app.textViews["Bounded source text"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 10), app.debugDescription)
        wait(for: [expectation(for: NSPredicate(format: "value CONTAINS %@", "// typed before a resize"), evaluatedWith: source)], timeout: 10)
    }
    func testFullScreenGivesTheReaderTheWholeWorkspace() throws {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let app = launchInAWideWindow()
        let file = row("Example.swift", in: app)
        let library = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Projects, Studio Server")).firstMatch
        file.tap()
        XCTAssertTrue(app.buttons["reader-edit"].waitForExistence(timeout: 15), app.debugDescription)
        let usesWorkspace = app.otherElements["workspace-reader"].firstMatch.exists
        if isPad { XCTAssertTrue(usesWorkspace, "A landscape iPad shows the split workspace") }
        if usesWorkspace {
            XCTAssertTrue(file.isHittable, "the folder is beside the reader: " + app.debugDescription)
            XCTAssertTrue(library.isHittable, "and so is the library: " + app.debugDescription)
        }
        enterReaderFullScreen(in: app)
        XCTAssertTrue(app.buttons["reader-exit-full-screen"].waitForExistence(timeout: 5), app.debugDescription)
        let gone = expectation(for: NSPredicate(format: "exists == false OR hittable == false"), evaluatedWith: file)
        wait(for: [gone], timeout: 5)
        XCTAssertFalse(library.exists && library.isHittable, app.debugDescription)
        if !usesWorkspace {
            XCTAssertFalse(app.navigationBars.buttons["Projects"].exists, "no way back shows in full screen: " + app.debugDescription)
        }
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Full-screen reader"; capture.lifetime = .keepAlways; add(capture)
        if usesWorkspace {
            // Narrowing the window past the workspace builds the reader again in a stack, and widening
            // it builds the workspace again; full screen holds through both.
            resizeWindow(of: app, toWidthFraction: 0.35)
            let reader = app.otherElements["workspace-reader"].firstMatch
            XCTAssertTrue(reader.waitForNonExistence(timeout: 10), "the narrow window uses the stack: " + app.debugDescription)
            XCTAssertTrue(app.buttons["reader-exit-full-screen"].waitForExistence(timeout: 10), "and stays full screen: " + app.debugDescription)
            XCTAssertFalse(app.buttons["reader-edit"].exists, app.debugDescription)
            resizeWindow(of: app, toWidthFraction: 1)
            XCTAssertTrue(reader.waitForExistence(timeout: 10), "the wide window uses the workspace again: " + app.debugDescription)
            XCTAssertTrue(app.buttons["reader-exit-full-screen"].waitForExistence(timeout: 10), "still full screen: " + app.debugDescription)
            wait(for: [expectation(for: NSPredicate(format: "exists == false OR hittable == false"), evaluatedWith: file)], timeout: 5)
            XCTAssertFalse(library.exists && library.isHittable, "with its columns closed: " + app.debugDescription)
        }
        app.buttons["reader-exit-full-screen"].tap()
        XCTAssertTrue(app.buttons["reader-edit"].waitForExistence(timeout: 5), app.debugDescription)
        if usesWorkspace {
            let back = expectation(for: NSPredicate(format: "exists == true AND hittable == true"), evaluatedWith: file)
            let libraryBack = expectation(for: NSPredicate(format: "exists == true AND hittable == true"), evaluatedWith: library)
            wait(for: [back, libraryBack], timeout: 5)
        } else {
            app.navigationBars.buttons["Projects"].tap()
            let folder = expectation(for: NSPredicate(format: "exists == true AND hittable == true"), evaluatedWith: file)
            wait(for: [folder], timeout: 5)
        }
    }

    func testFilteredDeletionRequiresReviewAndCanKeepVisibleItems() throws {
        let app = launch()
        choose("Select", for: "Empty", in: app)
        row("Example.swift", in: app).tap()
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("Example.swift\n")
        let review = app.buttons["review-selection"]
        expectation(for: NSPredicate(format: "label CONTAINS '1 hidden'"), evaluatedWith: review)
        waitForExpectations(timeout: 10)
        app.buttons["selection-delete"].tap()
        let keep = app.buttons["Keep Only Visible Items"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts["Delete 2 Items?"].exists)
        keep.tap()
        XCTAssertTrue(app.staticTexts["1 Selected"].waitForExistence(timeout: 5))
        app.buttons["selection-delete"].tap()
        XCTAssertTrue(app.alerts["Delete “Example.swift”?"].waitForExistence(timeout: 5))
        app.alerts.buttons["Cancel"].firstMatch.tap()
    }

    func testBatchCopyReviewsBothConflictsAndKeepsBothOriginals() throws {
        let app = launch()
        row("Reports", in: app).tap()
        choose("Select", for: "Linked notes.md", in: app)
        row("Weekly review.md", in: app).tap()
        app.buttons["review-selection"].tap()
        let copy = app.buttons["Copy Selected to Server… (2)"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), app.debugDescription); copy.tap()
        let server = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Studio Server · Demo, demo.invalid")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 10), app.debugDescription); server.tap()
        let here = app.buttons["copy-here"]
        XCTAssertTrue(here.waitForExistence(timeout: 15), app.debugDescription); here.tap()
        let both = app.buttons["Keep Both"]
        XCTAssertTrue(both.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["2 of these files are already in this folder"].exists, app.debugDescription)
        both.tap()
        XCTAssertTrue(app.navigationBars["Reports"].waitForExistence(timeout: 10))
        if app.buttons["selection-done"].exists { app.buttons["selection-done"].tap() }
        app.buttons["Folder actions"].tap()
        app.buttons["Downloads"].tap()
        app.buttons["Uploads & Copies"].tap()
        for name in ["Linked notes 2.md", "Weekly review 2.md"] {
            let file = app.staticTexts[name].firstMatch
            XCTAssertTrue(file.waitForExistence(timeout: 20), app.debugDescription)
            file.press(forDuration: 1)
            app.buttons["Remove"].firstMatch.tap()
        }
    }

    func testBatchDownloadsKeepTheFolderAndExcludeDirectories() throws {
        let app = launch()
        let list = app.collectionViews["download-items"]
        let names = ["Example.swift", "Binary.txt"]
        func showDownloads() {
            app.buttons["Folder actions"].tap()
            app.buttons["Downloads"].tap()
            XCTAssertTrue(list.waitForExistence(timeout: 10), app.debugDescription)
        }
        // The demo queue persists across launches. Count only new rows in the
        // sheet. The underlying Projects folder also contains all three names.
        showDownloads()
        let counts = names.map { list.staticTexts.matching(identifier: $0).count }
        let saves = list.buttons.matching(identifier: "Save to Files")
        let existing = saves.count
        app.navigationBars["Downloads"].buttons["Done"].tap()
        XCTAssertTrue(list.waitForNonExistence(timeout: 5))
        choose("Select", for: "Empty", in: app)
        row("Binary.txt", in: app).tap()
        row("Example.swift", in: app).tap()
        XCTAssertTrue(app.staticTexts["3 Selected"].waitForExistence(timeout: 5))
        app.buttons["review-selection"].tap()
        let download = app.buttons["Download Selected (2)"]
        XCTAssertTrue(download.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Copy Selected to Server… (2)"].exists)
        XCTAssertTrue(app.staticTexts["Move or delete only"].exists)
        download.tap()
        XCTAssertTrue(app.buttons["selection-done"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(row("Example.swift", in: app).isHittable)
        showDownloads()
        XCTAssertTrue(saves.element(boundBy: existing + 1).waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(saves.count, existing + 2)
        XCTAssertFalse(list.staticTexts["Empty"].exists, list.debugDescription)
        app.buttons["Uploads & Copies"].tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 5))
        app.buttons["Downloads"].tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        for (name, count) in zip(names, counts) {
            let files = list.staticTexts.matching(identifier: name)
            XCTAssertEqual(files.count, count + 1, list.debugDescription)
            let file = files.element(boundBy: count)
            file.press(forDuration: 1)
            app.buttons["Remove"].firstMatch.tap()
            XCTAssertTrue(file.waitForNonExistence(timeout: 5))
        }
    }

    func testQuickOpenReturnFindsACachedFileAndPathsUseTheActiveServer() throws {
        let app = launch()
        let field = app.textFields["File name or absolute path"]
        app.typeKey("p", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(); field.typeText("Example.swi\n")
        XCTAssertTrue(app.navigationBars["Example.swift"].waitForExistence(timeout: 10), app.debugDescription)
        let source = app.textViews["Bounded source text"]
        XCTAssertTrue(source.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue((source.value as? String ?? "").contains("let fileLimit = 2_097_152"))

        app.typeKey("p", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(); field.typeText("/Projects/Reports/2026/Quarterly review.md")
        let open = app.buttons["Open Path"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(open.isEnabled, "Quick Open uses the active connection")
        XCTAssertFalse(app.buttons["quick-open-result"].exists)
        let server = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR (label == %@ AND value == %@)",
            "Server, Studio Server · Demo", "Server", "Studio Server · Demo")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 5), app.debugDescription)
        server.tap()
        app.buttons["Choose a server"].tap()
        XCTAssertFalse(open.isEnabled, "Clearing the server removes permission to open the absolute path")
        let cleared = app.buttons.matching(NSPredicate(format: "label == %@ OR (label == %@ AND value == %@)",
            "Server, Choose a server", "Server", "Choose a server")).firstMatch
        XCTAssertTrue(cleared.waitForExistence(timeout: 5), app.debugDescription); cleared.tap()
        let demo = app.buttons["Studio Server · Demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 5), app.debugDescription); demo.tap()
        XCTAssertTrue(open.isEnabled)
        field.tap(); field.typeText("\n")
        XCTAssertTrue(app.navigationBars["Quarterly review.md"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(source.exists, "The new title must not retain the previous document")
        app.buttons["Source"].tap()
        XCTAssertTrue(source.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue((source.value as? String ?? "").hasPrefix("# A little closer to home"))
    }

    func testCopyPickerJumpsToRootAndCancelsWithoutChangingTheSource() {
        let app = launch()
        row("Example.swift", in: app).press(forDuration: 1)
        app.buttons["Copy to Server…"].tap()
        let server = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Studio Server · Demo, demo.invalid")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 10)); server.tap()
        let options = app.buttons["Folder Options"]
        XCTAssertTrue(options.waitForExistence(timeout: 10), app.debugDescription)
        options.tap()
        XCTAssertTrue(app.buttons["Show Hidden Folders"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["/Projects/Reports"].exists, app.debugDescription)
        app.buttons["/"].tap()
        XCTAssertTrue(app.navigationBars["/"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row("Example.swift", in: app).isHittable)
    }

    func testHomeRemovesAFavouriteWithoutRemovingItsDemoServer() {
        continueAfterFailure = false
        let app = XCUIApplication.underTest(); app.launchArguments = ["--demo"]; app.launch()
        let reports = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reports, Studio Server")).firstMatch
        XCTAssertTrue(reports.waitForExistence(timeout: 15))
        reports.swipeLeft()
        let remove = app.buttons["Remove Favourite"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        remove.tap()
        XCTAssertTrue(reports.waitForNonExistence(timeout: 5))
        let server = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Studio Server · Demo, demo.invalid")).firstMatch
        XCTAssertTrue(server.exists)
        server.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Disconnect"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Edit Connection"].exists)
        XCTAssertFalse(app.buttons["Delete Connection"].exists)
    }

    func testNewFileValidatesInlineAndOpensTheEditorForTheFirstSave() {
        let app = launch()
        app.buttons["Folder actions"].tap()
        app.buttons["New File"].tap()
        let field = app.textFields["File name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.tap(); field.typeText("Example.swift")
        XCTAssertTrue(app.staticTexts["That name is already in use."].waitForExistence(timeout: 5))
        let create = app.buttons["Create"]
        XCTAssertFalse(create.isEnabled)
        field.typeText(".txt")
        create.tap()
        let text = waitForEditor(in: app)
        text.typeText("first edit")
        app.buttons["editor-save"].tap()
        XCTAssertTrue(app.staticTexts["Saved"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["editor-close"].tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Example.swift.txt"].waitForExistence(timeout: 10))
        app.buttons["Document actions"].tap()
        app.buttons["Show in Folder"].tap()
        XCTAssertTrue(row("Example.swift.txt", in: app).waitForExistence(timeout: 10), app.debugDescription)
    }

    func testQuickOpenArrowsKeepTheFieldEditingAndReturnOpensTheSelection() {
        let app = launch()
        app.typeKey("p", modifierFlags: .command)
        let field = app.textFields["File name or absolute path"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        let hits = app.buttons.matching(identifier: "quick-open-result")
        XCTAssertTrue(hits.element(boundBy: 1).waitForExistence(timeout: 5))
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(hits.element(boundBy: 1).waitForSelection(timeout: 5), app.debugDescription)
        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(hits.element(boundBy: 0).waitForSelection(timeout: 5), app.debugDescription)
        field.typeText("Example")
        XCTAssertEqual(field.value as? String, "Example")
        field.typeText(".swift\n")
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Example.swift"].waitForExistence(timeout: 10))
    }

    func testEditorShortcutsOpenLineAndCopyPromptsAndCloseTheEditor() {
        let app = launch()
        row("Example.swift", in: app).tap()
        let text = edit(in: app)
        text.tap()
        app.typeKey("l", modifierFlags: .command)
        let line = app.alerts["Go to Line"]
        XCTAssertTrue(line.waitForExistence(timeout: 5), app.debugDescription)
        line.buttons["Cancel"].tap()
        app.typeKey("s", modifierFlags: [.command, .shift])
        let copy = app.alerts["Save a Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), app.debugDescription)
        copy.buttons["Cancel"].tap()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Example.swift"].waitForExistence(timeout: 10))
    }

    func testNewFolderIsAvailableToQuickOpen() throws {
        let app = launch()
        app.buttons["Folder actions"].tap()
        app.buttons["New Folder"].tap()
        let alert = app.alerts["New Folder"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.textFields.firstMatch.typeText("Demo Archive")
        alert.buttons["Create"].tap()
        XCTAssertTrue(row("Demo Archive", in: app).waitForExistence(timeout: 10))
        app.typeKey("p", modifierFlags: .command)
        let field = app.textFields["File name or absolute path"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(); field.typeText("Demo Arch")
        let found = app.buttons.matching(identifier: "quick-open-result")
            .matching(NSPredicate(format: "label BEGINSWITH 'Demo Archive'")).firstMatch
        XCTAssertTrue(found.waitForExistence(timeout: 5))
        found.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Demo Archive"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["This folder is empty"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testSelectingSeveralItemsDeletesThemTogetherAfterAsking() throws {
        let app = launch()
        choose("Select", for: "Empty", in: app)
        XCTAssertTrue(app.buttons["selection-done"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(row("Empty", in: app).isSelected)
        row("Thousand files", in: app).tap()
        XCTAssertTrue(app.staticTexts["2 Selected"].waitForExistence(timeout: 5), app.debugDescription)
        // Tapping a marked row again unmarks it; marking doesn't open anything.
        row("Thousand files", in: app).tap()
        XCTAssertTrue(app.staticTexts["1 Selected"].waitForExistence(timeout: 5))
        row("Thousand files", in: app).tap()
        app.buttons["selection-delete"].tap()
        let alert = app.alerts["Delete 2 Items?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), app.debugDescription)
        // Cancel deletes nothing.
        alert.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(row("Thousand files", in: app).waitForExistence(timeout: 5))
        app.buttons["selection-delete"].tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5)); alert.buttons["Delete 2 Items"].firstMatch.tap()
        // Said once it is done; a thousand files and two folders go in one count.
        XCTAssertTrue(app.staticTexts["Deleted 1,002 items"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(row("Thousand files", in: app).waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(row("Empty", in: app).exists)
        XCTAssertFalse(app.buttons["selection-done"].exists, "marking ends once its items are being deleted")
        XCTAssertTrue(row("Reports", in: app).exists, "what wasn't marked stays")
    }

    func testMovingAFileIntoAnotherFolder() throws {
        let app = launch()
        choose("Move…", for: "Example.swift", in: app)
        let moveHere = app.buttons["move-here"]
        XCTAssertTrue(moveHere.waitForExistence(timeout: 10), app.debugDescription)
        // It opens on the folder the file is in, where there is nowhere to move it to.
        XCTAssertFalse(moveHere.isEnabled)
        let empty = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Empty,")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 10), app.debugDescription); empty.tap()
        let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: moveHere)
        wait(for: [enabled], timeout: 10)
        moveHere.tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: row("Example.swift", in: app))
        wait(for: [gone], timeout: 10)
        XCTAssertTrue(app.staticTexts["Moved “Example.swift” to Empty"].waitForExistence(timeout: 5), app.debugDescription)
        row("Empty", in: app).tap()
        XCTAssertTrue(row("Example.swift", in: app).waitForExistence(timeout: 10), app.debugDescription)
    }

    /// Marking rows and moving them together leaves nothing marked, so the folder stops marking.
    func testMovingSeveralMarkedItemsEndsTheSelection() throws {
        let app = launch()
        choose("Select", for: "Example.swift", in: app)
        XCTAssertTrue(app.buttons["selection-done"].waitForExistence(timeout: 5), app.debugDescription)
        row("Icon.svg", in: app).tap()
        XCTAssertTrue(app.staticTexts["2 Selected"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["selection-move"].tap()
        let moveHere = app.buttons["move-here"]
        XCTAssertTrue(moveHere.waitForExistence(timeout: 10), app.debugDescription)
        let empty = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Empty,")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 10), app.debugDescription); empty.tap()
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: moveHere)], timeout: 10)
        moveHere.tap()
        XCTAssertTrue(app.staticTexts["Moved 2 items to Empty"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(row("Example.swift", in: app).waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["selection-done"].waitForNonExistence(timeout: 5), "with nothing left marked the folder stops marking")
    }

    func testANameAlreadyAtTheDestinationIsAskedAboutBeforeAnythingMoves() throws {
        let app = launch()
        @discardableResult func moveIntoEmpty(_ name: String) -> XCUIElement {
            choose("Move…", for: name, in: app)
            let moveHere = app.buttons["move-here"]
            XCTAssertTrue(moveHere.waitForExistence(timeout: 10), app.debugDescription)
            let empty = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Empty,")).firstMatch
            XCTAssertTrue(empty.waitForExistence(timeout: 10), app.debugDescription); empty.tap()
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: moveHere)], timeout: 10)
            moveHere.tap()
            return moveHere
        }
        moveIntoEmpty("Reports")
        XCTAssertTrue(row("Reports", in: app).waitForNonExistence(timeout: 10), app.debugDescription)
        // Another folder takes the name the first one had, and is sent after it.
        choose("Rename…", for: "Thousand files", in: app)
        let field = app.textFields["rename-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.typeText("Reports")
        XCTAssertEqual(field.value as? String, "Reports", "a folder's whole name is selected, so typing replaces it")
        app.alerts.buttons["Rename"].firstMatch.tap()
        XCTAssertTrue(row("Reports", in: app).waitForExistence(timeout: 10), app.debugDescription)

        let moveHere = moveIntoEmpty("Reports")
        let keepBoth = app.buttons["Keep Both"]
        XCTAssertTrue(keepBoth.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["“Reports” is already in this folder"].exists, app.debugDescription)
        XCTAssertFalse(app.buttons["Replace"].exists, "a folder is never replaced, so it isn't offered")
        // Turned away, nothing has moved and the sheet is still there to choose again.
        if app.buttons["Cancel"].firstMatch.isHittable, app.sheets.buttons["Cancel"].exists { app.sheets.buttons["Cancel"].firstMatch.tap() }
        else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap() }
        XCTAssertTrue(keepBoth.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(moveHere.exists, "turning the question away leaves the move still to be made")
        moveHere.tap()
        XCTAssertTrue(keepBoth.waitForExistence(timeout: 10), app.debugDescription); keepBoth.tap()
        XCTAssertTrue(moveHere.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(row("Reports", in: app).waitForNonExistence(timeout: 10), app.debugDescription)
        row("Empty", in: app).tap()
        XCTAssertTrue(row("Reports 2", in: app).waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(row("Reports", in: app).exists, "both are there, the second under a numbered name")
    }
}

@MainActor
final class RealServerUITests: XCTestCase {
    private let keyName = "RemoteFiles iPhone - MacBook"
    private func enabled() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTEFILES_REAL_SERVER"] == "1", "Explicit real-server setup required")
        continueAfterFailure = false
    }

    func testPreparePublicIdentity() throws {
        try enabled()
        let app = XCUIApplication.underTest()
        app.launch()
        app.buttons["Settings"].tap()
        app.buttons["SSH Keys"].tap()
        let existing = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", keyName)).firstMatch
        if existing.waitForExistence(timeout: 2) {
            existing.tap()
        } else {
            try XCTUnwrap(app.buttons.matching(identifier: "Generate Key").allElementsBoundByIndex.first(where: { $0.isHittable })).tap()
            let name = app.textFields.firstMatch
            XCTAssertTrue(name.waitForExistence(timeout: 5))
            name.tap(); name.typeText(keyName)
            // The on-screen keyboard moves the sheet as it comes up, and a tap made meanwhile misses.
            let made = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "ssh-ed25519 ")).firstMatch
            for _ in 0..<4 where !made.exists {
                sleep(2)
                if app.buttons["Hide keyboard"].exists { app.buttons["Hide keyboard"].tap(); sleep(1) }
                if let button = app.buttons.matching(identifier: "Generate Key").allElementsBoundByIndex.last(where: { $0.isHittable }), app.navigationBars["Generate Key"].exists { button.tap() }
                _ = made.waitForExistence(timeout: 4)
            }
        }
        let publicKey = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "ssh-ed25519 ")).firstMatch
        XCTAssertTrue(publicKey.waitForExistence(timeout: 10))
        print("REMOTEFILES_PUBLIC_KEY=\(publicKey.label)")
    }
}


extension RealServerUITests {
    func testRealServerBrowseAndRefresh() throws {
        try enabled()
        let env = ProcessInfo.processInfo.environment
        let host = try XCTUnwrap(env["REMOTEFILES_REAL_HOST"])
        let username = try XCTUnwrap(env["REMOTEFILES_REAL_USER"])
        let directory = try XCTUnwrap(env["REMOTEFILES_REAL_DIRECTORY"])
        let fingerprint = try XCTUnwrap(env["REMOTEFILES_REAL_FINGERPRINT"])
        let app = XCUIApplication.underTest()
        app.launch()
        let connectionName = "My MacBook"
        let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", connectionName + ",")).firstMatch
        if !connection.waitForExistence(timeout: 2) {
            app.buttons["Add Connection"].tap()
            for (label, value) in [("Display name", connectionName), ("Hostname or IP address", host), ("Account username", username), ("Starting directory (optional)", directory)] {
                let field = app.textFields[label]
                if !field.isHittable { app.swipeUp() }
                field.tap(); field.typeText(value)
            }
            app.buttons["Save"].tap()
        }
        XCTAssertTrue(connection.waitForExistence(timeout: 10))
        connection.tap()
        let trust = app.buttons["Trust & Connect"]
        if trust.waitForExistence(timeout: 12) {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fingerprint)).firstMatch.exists,
                          "Host fingerprint must match the independently read Mac host key")
            trust.tap()
        }
        let fixtures = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fixtures,")).firstMatch
        XCTAssertTrue(fixtures.waitForExistence(timeout: 20), app.debugDescription)
        if !fixtures.isHittable { app.swipeUp() }
        fixtures.tap()
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Live-server-report.md,")).firstMatch
        XCTAssertTrue(report.waitForExistence(timeout: 10), app.debugDescription)
        report.tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 10))
        let first = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "initial connection")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10), app.debugDescription)
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Real server rendered report"; capture.lifetime = .keepAlways; add(capture)
        app.buttons["Source"].tap()
        XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 5))
        print("REMOTEFILES_READY_FOR_SERVER_UPDATE")
        let updated = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "updated on the real Mac")).firstMatch
        for _ in 0..<10 {
            app.buttons["Document actions"].tap()
            app.buttons["Refresh"].tap()
            if updated.waitForExistence(timeout: 5) { break }
        }
        XCTAssertTrue(updated.exists, "Refresh must fetch the changed real-server bytes")
        app.buttons["Rendered"].tap()
        XCTAssertTrue(updated.waitForExistence(timeout: 5))
        let refreshed = XCTAttachment(screenshot: app.screenshot()); refreshed.name = "Real server refreshed report"; refreshed.lifetime = .keepAlways; add(refreshed)
        app.navigationBars.buttons["Fixtures"].tap()
        XCTAssertTrue(report.waitForExistence(timeout: 5))
    }
}


extension RealServerUITests {
    func testSavedConnectionReopensRealProject() throws {
        try enabled()
        let app = XCUIApplication.underTest()
        app.launch()
        let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "My MacBook,")).firstMatch
        XCTAssertTrue(connection.waitForExistence(timeout: 10))
        connection.tap()
        let docs = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "docs,")).firstMatch
        XCTAssertTrue(docs.waitForExistence(timeout: 20), app.debugDescription)
        app.buttons["Folder actions"].tap()
        if app.buttons["Add Favourite"].exists { app.buttons["Add Favourite"].tap() }
        else { app.tap() }
        docs.tap()
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "READER_PERFORMANCE.md,")).firstMatch
        // The lazy folder list only creates rows near the screen; scroll until the report row exists.
        for _ in 0..<10 where !report.waitForExistence(timeout: 2) { app.swipeUp() }
        XCTAssertTrue(report.exists, app.debugDescription)
        if !report.isHittable { app.swipeUp() }
        report.tap()
        XCTAssertTrue(app.scrollViews["Rendered Markdown document"].waitForExistence(timeout: 10))
        let heading = app.staticTexts["Cold-reader performance investigation"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Real project report over SFTP"; capture.lifetime = .keepAlways; add(capture)
    }
}


extension RealServerUITests {
    func testStandaloneImagePDFAndText() throws {
        try enabled()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTEFILES_FORMAT_FIXTURES"] == "1",
                          "Generate format fixtures in the Image checks SFTP folder first")
        let app = XCUIApplication.underTest(); app.launch()
        let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Image checks,")).firstMatch
        XCTAssertTrue(connection.waitForExistence(timeout: 10)); connection.tap()

        func open(_ name: String) {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 20), app.debugDescription)
            if !row.isHittable { app.swipeUp() }
            row.tap()
        }
        func back() { app.navigationBars.buttons["remote-images"].tap() }

        open("sample.png")
        let image = app.buttons["Open image sample.png full screen"]
        XCTAssertTrue(image.waitForExistence(timeout: 30), app.debugDescription)
        image.tap()
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 10))
        app.buttons["Done"].tap(); back()

        open("sample.pdf")
        XCTAssertTrue(app.staticTexts.matching(identifier: "PDF page indicator").matching(NSPredicate(format: "label == %@", "Page 1 of 1")).firstMatch.waitForExistence(timeout: 30), app.debugDescription)
        let pdf = XCTAttachment(screenshot: app.screenshot()); pdf.name = "Real SFTP PDF preview"; pdf.lifetime = .keepAlways; add(pdf)
        back()

        open("sample.csv")
        XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "name,count")).firstMatch.exists)
    }
}

extension RealServerUITests {
    func testAuditRemoteInlineImages() throws {
        try enabled()
        let app = XCUIApplication.underTest(); app.launch()
        let audit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "audit.md,")).firstMatch
        XCTAssertTrue(audit.waitForExistence(timeout: 10), app.debugDescription)
        if !audit.isHittable { app.swipeUp() }
        audit.tap()
        let image = app.buttons["Open image 01-wardrobe-before.png"]
        let placeholder = app.staticTexts["01-wardrobe-before.png"]
        let scroll = app.scrollViews["Rendered Markdown document"]
        for _ in 0..<18 {
            if (image.exists && image.isHittable) || (placeholder.exists && placeholder.isHittable) { break }
            // Stop on the resource row instead of racing past it and cancelling its lazy fetch.
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(image.waitForExistence(timeout: 60), app.debugDescription)
        if !image.isHittable { app.swipeUp() }
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Real audit inline SFTP image"; capture.lifetime = .keepAlways; add(capture)
        image.tap()
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Share"].isEnabled)
        app.pinch(withScale: 2, velocity: 1)
        let full = XCTAttachment(screenshot: app.screenshot()); full.name = "Remote image zoom viewer"; full.lifetime = .keepAlways; add(full)
        app.buttons["Share"].tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 5) || app.buttons["Copy"].exists, app.debugDescription)
    }
}


extension RealServerUITests {
    func testRelativeLargeAndMissingImages() throws {
        try enabled()
        let app = XCUIApplication.underTest(); app.launch()
        let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Image checks,")).firstMatch
        if !connection.waitForExistence(timeout: 2) {
            let add = app.buttons["Add Connection"]
            if !add.isHittable { app.swipeUp() }
            add.tap()
            let host = try XCTUnwrap(ProcessInfo.processInfo.environment["REMOTEFILES_REAL_HOST"])
            for (label, value) in [("Display name", "Image checks"), ("Hostname or IP address", host), ("Account username", "iris"), ("Starting directory (optional)", "/Users/iris/Developer/RemoteFiles/.test-server/remote-images")] {
                let field = app.textFields[label]
                if !field.isHittable { app.swipeUp() }
                field.tap(); field.typeText(value)
            }
            app.buttons["Save"].tap()
        }
        XCTAssertTrue(connection.waitForExistence(timeout: 10)); connection.tap()
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "images.md,")).firstMatch
        XCTAssertTrue(report.waitForExistence(timeout: 20), app.debugDescription); report.tap()
        let small = app.buttons["Open image small.png"].firstMatch
        XCTAssertTrue(small.waitForExistence(timeout: 20), app.debugDescription)
        let missing = app.staticTexts["missing.png"]
        for _ in 0..<5 {
            if missing.exists && missing.isHittable { break }; app.swipeUp()
        }
        XCTAssertTrue(app.buttons["Tap to retry"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        let failure = XCTAttachment(screenshot: app.screenshot()); failure.name = "Image failure with retry and open"; failure.lifetime = .keepAlways; add(failure)
        let large = app.buttons["Open image large-70mb.png"]
        for _ in 0..<4 { if large.exists && large.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(large.waitForExistence(timeout: 160), app.debugDescription)
        if !large.isHittable { app.swipeDown() }
        large.tap()
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 10))
        let share = app.buttons["Share"]
        let ready = NSPredicate(format: "enabled == true")
        expectation(for: ready, evaluatedWith: share)
        waitForExpectations(timeout: 30)
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Seventy MB SFTP image downsampled"; capture.lifetime = .keepAlways; add(capture)
        app.buttons["Done"].tap()
    }
}

extension RealServerUITests {
    func testImageFreeReadmeRendersBeforeAndAfterSourceSwitch() throws {
        try enabled()
        let app = XCUIApplication.underTest(); app.launch()
        let readme = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "README.md,")).firstMatch
        XCTAssertTrue(readme.waitForExistence(timeout: 10), app.debugDescription)
        if !readme.isHittable { app.swipeUp() }
        readme.tap()
        let heading = app.staticTexts["Build and run"]
        XCTAssertTrue(heading.waitForExistence(timeout: 12), "Image-free README must render visible content, not merely an empty scroll view.\n" + app.debugDescription)
        let initial = XCTAttachment(screenshot: app.screenshot()); initial.name = "README rendered"; initial.lifetime = .keepAlways; add(initial)
        app.buttons["Source"].tap()
        XCTAssertTrue(app.textViews["Bounded source text"].waitForExistence(timeout: 5))
        app.buttons["Rendered"].tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        app.buttons["Document actions"].tap(); app.buttons["Refresh"].tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
    }
}

extension RealServerUITests {
    func testBackgroundReconnectsToChangedRealServerDocument() throws {
        try enabled()
        let app = XCUIApplication.underTest()
        app.launch()
        let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Image checks,")).firstMatch
        XCTAssertTrue(connection.waitForExistence(timeout: 10), app.debugDescription)
        connection.tap()
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "lifecycle.md,")).firstMatch
        XCTAssertTrue(report.waitForExistence(timeout: 20), app.debugDescription)
        report.tap()
        XCTAssertTrue(app.staticTexts["Initial lifecycle revision"].waitForExistence(timeout: 15), app.debugDescription)

        print("REMOTEFILES_LIFECYCLE_CONNECTED_READY")
        Thread.sleep(forTimeInterval: 4)
        XCUIDevice.shared.press(.home)
        print("REMOTEFILES_LIFECYCLE_BACKGROUND_READY")
        // The host test harness changes the remote fixture while this app is backgrounded.
        Thread.sleep(forTimeInterval: 15)
        app.activate()

        let updated = app.staticTexts["Updated while backgrounded"]
        XCTAssertTrue(updated.waitForExistence(timeout: 25),
                      "Foregrounding must make a new SFTP read and display the changed server file.\n" + app.debugDescription)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Connection paused while the app is in the background")).firstMatch.exists)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Foreground reconnect fetched changed server document"
        capture.lifetime = .keepAlways
        add(capture)
    }

    func testLocalNetworkDeniedAndRestored() throws {
        try enabled()
        let host = try XCTUnwrap(ProcessInfo.processInfo.environment["REMOTEFILES_LAN_HOST"])
        let fingerprint = try XCTUnwrap(ProcessInfo.processInfo.environment["REMOTEFILES_LAN_FINGERPRINT"])
        let app = XCUIApplication.underTest()
        app.launch()
        let localProfile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Local network check,")).firstMatch
        if !localProfile.waitForExistence(timeout: 2) {
            let add = app.buttons["Add Connection"]
            if !add.isHittable { app.swipeUp() }
            add.tap()
            for (label, value) in [("Display name", "Local network check"),
                                   ("Hostname or IP address", host),
                                   ("Account username", "iris"),
                                   ("Starting directory (optional)", "/Users/iris/Developer/RemoteFiles/.test-server/remote-images")] {
                let field = app.textFields[label]
                if !field.isHittable { app.swipeUp() }
                field.tap(); field.typeText(value)
            }
            app.buttons["Save"].tap()
        }
        XCTAssertTrue(localProfile.waitForExistence(timeout: 10), app.debugDescription)
        localProfile.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.alerts.firstMatch.waitForExistence(timeout: 5) {
            let deny = springboard.alerts.firstMatch.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Don")).firstMatch
            XCTAssertTrue(deny.exists, springboard.alerts.firstMatch.debugDescription)
            deny.tap()
        }

        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        let privacy = settings.buttons["Privacy & Security"]
        if !privacy.isHittable { for _ in 0..<6 where !privacy.isHittable { settings.swipeUp() } }
        XCTAssertTrue(privacy.waitForExistence(timeout: 5), settings.debugDescription)
        privacy.tap()
        let local = settings.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Local Network")).firstMatch
        if !local.isHittable { for _ in 0..<5 where !local.isHittable { settings.swipeUp() } }
        XCTAssertTrue(local.waitForExistence(timeout: 5), settings.debugDescription)
        local.tap()
        let permission = settings.switches["RemoteFiles"]
        if !permission.isHittable { for _ in 0..<8 where !permission.isHittable { settings.swipeUp() } }
        XCTAssertTrue(permission.waitForExistence(timeout: 5), settings.debugDescription)
        permission.tap()
        let permissionToggle = settings.switches["Local Network"]
        XCTAssertTrue(permissionToggle.waitForExistence(timeout: 5), settings.debugDescription)
        if permissionToggle.value as? String != "0" {
            permissionToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        }
        XCTAssertEqual(permissionToggle.value as? String, "0")
        defer {
            settings.activate()
            if permissionToggle.value as? String == "0" {
                permissionToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            }
        }

        app.activate()
        let denied = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Local Network")).firstMatch
        XCTAssertTrue(denied.waitForExistence(timeout: 15), "A denied LAN connection needs actionable guidance.\n" + app.debugDescription)
        let retainedFile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "images.md,")).firstMatch
        XCTAssertTrue(app.buttons["Try Again"].exists || retainedFile.exists,
                      "The folder must remain navigable, with either retry or its previously loaded entries.")
        let failure = XCTAttachment(screenshot: app.screenshot())
        failure.name = "Local Network denied with Settings guidance"
        failure.lifetime = .keepAlways
        add(failure)

        settings.activate()
        permissionToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(permissionToggle.value as? String, "1")
        app.activate()
        let trust = app.buttons["Trust & Connect"]
        if trust.waitForExistence(timeout: 15) {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fingerprint)).firstMatch.exists)
            trust.tap()
        }
        let report = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "images.md,")).firstMatch
        XCTAssertTrue(report.waitForExistence(timeout: 25), "Re-enabling permission should permit the LAN SFTP read.\n" + app.debugDescription)
        app.navigationBars.buttons["RemoteFiles"].tap()
        localProfile.press(forDuration: 1)
        app.buttons["Delete Connection"].tap()
        XCTAssertFalse(localProfile.exists)
    }
}

/// Opt-in hardware acceptance of copies between folders of a real server: a transfer whose network is cut
/// stops, keeps what it sent and continues on Retry, and one left in the background either goes on or stops
/// and can be finished. The server side cuts and restores the network and compares the files afterwards
/// (docs/REAL_SERVER_ACCEPTANCE.md, 21 November 2026). `REMOTEFILES_TRANSFER_DIRECTORY` holds a large
/// `big.bin` and an `inbox` folder.
extension RealServerUITests {
    private struct TransferServer { let host: String, port: String, user: String, directory: String, fingerprint: String }
    private func transferServer() throws -> TransferServer {
        let env = ProcessInfo.processInfo.environment
        return TransferServer(host: try XCTUnwrap(env["REMOTEFILES_TRANSFER_HOST"]), port: try XCTUnwrap(env["REMOTEFILES_TRANSFER_PORT"]),
                              user: try XCTUnwrap(env["REMOTEFILES_TRANSFER_USER"]), directory: try XCTUnwrap(env["REMOTEFILES_TRANSFER_DIRECTORY"]),
                              fingerprint: try XCTUnwrap(env["REMOTEFILES_TRANSFER_FINGERPRINT"]))
    }
    private static let transferConnection = "Transfer fixture", inboxConnection = "Transfer inbox"

    /// Opens the fixture's folder, adding its connection and trusting its host key the first time. `inbox`
    /// opens the fixture's `inbox` folder as a second connection of its own.
    private func openTransferFixture(in app: XCUIApplication, _ server: TransferServer, inbox: Bool = false) {
        // Every journey that copies opens this connection first, from Home.
        if !inbox { startWithNoTransfers(in: app) }
        let name = inbox ? Self.inboxConnection : Self.transferConnection
        let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
        if !connection.waitForExistence(timeout: 5) {
            app.buttons["Add Connection"].firstMatch.tap()
            for (label, value) in [("Display name", name), ("Hostname or IP address", server.host), ("Account username", server.user),
                                   ("Starting directory (optional)", server.directory + (inbox ? "/inbox" : ""))] {
                let field = app.textFields[label]
                if !field.isHittable { app.swipeUp() }
                field.tap(); field.typeText(value)
            }
            app.expandAdvancedConnectionOptions()
            // The row's label and the field's own are read together, so the label only begins with the name.
            let port = app.textFields.matching(NSPredicate(format: "label BEGINSWITH %@", "SSH port")).firstMatch
            // An on-screen keyboard, there when no hardware keyboard is attached, covers the foot of the form.
            let hideKeyboard = app.buttons["Hide keyboard"]
            if !(port.exists && port.isHittable), hideKeyboard.exists { hideKeyboard.tap(); sleep(1) }
            for _ in 0..<4 { if port.exists && port.isHittable { break }; app.swipeUp() }
            // A tap on Advanced made while the keyboard was still moving the sheet misses, and the row stays closed.
            if !port.exists {
                let advanced = app.buttons["Advanced"].firstMatch
                if advanced.exists { advanced.tap(); sleep(1) }
                for _ in 0..<3 { if port.exists && port.isHittable { break }; app.swipeUp() }
            }
            // The form is a sheet shorter than the screen, and a row below its foot still counts as hittable:
            // a tap there falls outside the sheet and closes it. So the form itself is drawn up first.
            let handle = app.buttons["Advanced"].firstMatch
            if handle.exists, port.exists, port.frame.midY > handle.frame.maxY {
                let from = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -360)))
                sleep(1)
            }

            XCTAssertTrue(port.exists && port.isHittable, app.debugDescription)
            // The element spans the row; the field is at its trailing edge, and a tap past its digits puts
            // the insertion point after them.
            // Where the element is the field alone and not its row, its last few points don't take the tap.
            port.coordinate(withNormalizedOffset: CGVector(dx: port.frame.width > 400 && port.frame.width < 600 ? 0.97 : 0.995, dy: 0.5)).tap()
            sleep(2)
            // Typed at the app, which sends it to the field with the insertion point: with an on-screen
            // keyboard up the form moves under it and the field is not always found by its label.
            // Where the tap leaves the insertion point isn't certain, so what is there is selected and replaced.
            port.press(forDuration: 1.0)
            let selectAll = app.menuItems["Select All"]
            if selectAll.waitForExistence(timeout: 3) { selectAll.tap(); app.typeText(server.port) }
            else { app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5) + server.port) }
            // The insertion point was before the "22" already there, not after it: take back what was
            // typed and type only what goes in front, for a port that ends in 22.
            if (port.value as? String) == server.port + "22", server.port.hasSuffix("22") {
                app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: server.port.count) + String(server.port.dropLast(2)))
            }
            if hideKeyboard.exists, hideKeyboard.isHittable { hideKeyboard.tap() }
            XCTAssertTrue(port.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertEqual(port.value as? String, server.port, app.debugDescription)
            // An on-screen keyboard coming up moves the sheet, and a tap aimed at Save where it was misses.
            let form = app.navigationBars["Add Connection"]
            for _ in 0..<3 where form.exists {
                sleep(1)
                if hideKeyboard.exists, hideKeyboard.isHittable { hideKeyboard.tap(); sleep(1) }
                app.buttons["Save"].tap()
                _ = form.waitForNonExistence(timeout: 4)
            }
        }
        XCTAssertTrue(connection.waitForExistence(timeout: 15), app.debugDescription)
        connection.tap()
        let trust = app.buttons["Trust & Connect"]
        if trust.waitForExistence(timeout: 12) {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", server.fingerprint)).firstMatch.exists,
                          "The host fingerprint must match the one read on the server. " + app.debugDescription)
            trust.tap()
        }
        if inbox {
            XCTAssertTrue(app.navigationBars["inbox"].waitForExistence(timeout: 30), app.debugDescription)
        } else {
            let file = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "big.bin,")).firstMatch
            XCTAssertTrue(file.waitForExistence(timeout: 30), app.debugDescription)
        }
    }

    /// Copies `big.bin` into `inbox`, answering a taken name if the folder already holds one: to that folder of
    /// the same connection, or to the second connection, which starts in it.
    private func copyBigFileToInbox(in app: XCUIApplication, answering answer: String? = nil, overSecondConnection: Bool = false) {
        let file = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "big.bin,")).firstMatch
        file.press(forDuration: 1.2)
        let copy = app.buttons["Copy to Server…"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10), app.debugDescription); copy.tap()
        // The window's own list of connections stays in the tree behind the chooser; its rows end with their state.
        let name = overSecondConnection ? Self.inboxConnection : Self.transferConnection
        let server = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND NOT (label ENDSWITH %@)", name + ",", "nected")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 10), app.debugDescription); server.tap()
        if !overSecondConnection {
            let inbox = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "inbox,")).firstMatch
            XCTAssertTrue(inbox.waitForExistence(timeout: 30), app.debugDescription); inbox.tap()
        }
        let here = app.buttons["copy-here"]
        XCTAssertTrue(here.waitForExistence(timeout: 30), app.debugDescription); here.tap()
        if let answer {
            let button = app.buttons[answer]
            if button.waitForExistence(timeout: 8) { button.tap() }
        }
    }

    /// What each row of Transfers says of its transfer and where it went, as "Copied · inbox on Transfer
    /// fixture". Only the rows on screen, which is all of them for the one row a journey leaves itself.
    private func transferRows(in app: XCUIApplication) -> [String] {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", " · ", " on ")).allElementsBoundByIndex.map(\.label)
    }
    /// The list holds the journey's one transfer and nothing else, and it is finished: not stopped, waiting,
    /// under way or asking about a taken name.
    private static func isTheOneFinished(_ rows: [String]) -> Bool {
        rows.count == 1 && (rows[0].hasPrefix("Copied · ") || rows[0].hasPrefix("Uploaded · "))
    }
    /// Empties Transfers before a journey starts its copy, so that the list then holds that copy alone: a
    /// finished copy from an earlier run can't stand in for it, and a missing one shows as a missing row. Only
    /// finished and cancelled rows are cleared (**Clear Finished**, which removes nothing from a server). One
    /// an earlier run left unfinished is not this journey's to cancel, and Retry would reach it first, so the
    /// journey stops there.
    ///
    /// Called at Home, whose bar shows the Transfers button whenever the list holds anything at all. A
    /// folder's shows it only while something is under way or newly gone wrong.
    private func startWithNoTransfers(in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 15), "Home, where Transfers is offered. " + app.debugDescription)
        let status = app.buttons["transfer-manager"].firstMatch
        guard status.waitForExistence(timeout: 3) else { return }
        putAwayTransferBanner(covering: status); status.tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
        let clear = app.buttons["Clear Finished"]
        if clear.waitForExistence(timeout: 3) { clear.tap() }
        XCTAssertTrue(app.staticTexts["No Transfers"].waitForExistence(timeout: 10),
                      "An earlier run left transfers unfinished. Finish or remove them before this journey: \(transferRows(in: app))")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForNonExistence(timeout: 10))
    }

    /// With Transfers open, taps Retry until the list is the journey's one copy, finished: one that is running
    /// or queued offers Cancel, one that stopped offers Retry, and one whose name was taken offers that
    /// question. The list was emptied before the copy began (`startWithNoTransfers`), so its one row is that
    /// copy. Returns whether Retry was ever needed.
    private func finishTransfers(in app: XCUIApplication, within seconds: TimeInterval) -> Bool {
        // Any of them: a list can hold several transfers that stopped.
        let retry = app.buttons["Retry"].firstMatch, running = app.buttons["Cancel"].firstMatch
        let nameTaken = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Name Taken")).firstMatch
        var retried = false, finished = false
        let deadline = Date().addingTimeInterval(seconds)
        // What each row says, printed when it changes, so a run that never finishes shows where it stood.
        let states = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", " · ", "Retry"))
        var last = ""
        while Date() < deadline, !finished {
            let now = states.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
            if now != last { print("REMOTEFILES_TRANSFERS \(now)"); last = now }
            if retry.exists {
                // Retry is disabled while the copy it stopped is still letting go of its connection.
                if retry.isEnabled, retry.isHittable { retry.tap(); retried = true }
            } else if !running.exists, nameTaken.exists {
                // Nothing here answers that question, and the app rightly waits for an answer: a copy an
                // earlier run left unfinished has taken the name this run's copy was to have.
                XCTFail("A transfer is asking about a taken name, which this journey doesn't expect: \(now)")
                return retried
            } else if !running.exists, Self.isTheOneFinished(transferRows(in: app)) { finished = true; break }
            sleep(3)
        }
        XCTAssertTrue(finished, "The journey's one transfer must be listed, alone, as finished: \(transferRows(in: app)). " + app.debugDescription)
        return retried
    }

    private func attach(_ name: String, of app: XCUIApplication) {
        let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = name; capture.lifetime = .keepAlways; add(capture)
    }

    func testTransferStopsWhenItsNetworkIsCutAndRetryContinuesIt() throws {
        try enabled()
        let server = try transferServer()
        let app = XCUIApplication.underTest()
        app.launch()
        openTransferFixture(in: app, server)
        // An earlier journey may have left `big.bin` in the folder; this one is then kept beside it.
        copyBigFileToInbox(in: app, answering: "Keep Both")
        let status = app.buttons["transfer-manager"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30), "The folder shows the transfer's progress. " + app.debugDescription)
        print("REMOTEFILES_TRANSFER_STARTED")
        putAwayTransferBanner(covering: status); status.tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
        // The server side cuts the network once part of the file has arrived.
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 300), "A transfer whose network has gone must stop and offer Retry. " + app.debugDescription)
        let kept = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Retry continues from there")).firstMatch
        XCTAssertTrue(kept.waitForExistence(timeout: 15), "What was sent is kept for Retry. " + app.debugDescription)
        print("REMOTEFILES_TRANSFER_INTERRUPTED \(kept.label)")
        attach("Transfer interrupted with bytes kept", of: app)
        // The network comes back shortly; a Retry before then fails again and is offered again.
        _ = finishTransfers(in: app, within: 480)
        attach("Transfer finished after Retry", of: app)
        print("REMOTEFILES_TRANSFER_DONE")
    }

    func testTransferLeftInTheBackgroundGoesOnOrStopsAndCanBeFinished() throws {
        try enabled()
        let server = try transferServer()
        let app = XCUIApplication.underTest()
        app.launch()
        openTransferFixture(in: app, server)
        // An earlier journey may have left `big.bin` in the folder; this one is then kept beside it.
        copyBigFileToInbox(in: app, answering: "Keep Both")
        let status = app.buttons["transfer-manager"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30), app.debugDescription)
        sleep(4)
        XCUIDevice.shared.press(.home)
        sleep(30)
        app.activate()
        XCTAssertTrue(status.waitForExistence(timeout: 20), app.debugDescription)
        putAwayTransferBanner(covering: status); status.tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
        attach("Transfers after thirty seconds in the background", of: app)
        let retried = finishTransfers(in: app, within: 480)
        print("REMOTEFILES_BACKGROUND=\(retried ? "stopped and finished by Retry" : "went on")")
        attach("Transfers finished", of: app)
    }

    /// Two connections stay open side by side, the first folder is back at once, and a file copies from one
    /// connection to the other through this device.
    func testTwoServersStayConnectedWhileAFileCopiesBetweenThem() throws {
        try enabled()
        let server = try transferServer()
        let app = XCUIApplication.underTest()
        app.launch()
        openTransferFixture(in: app, server)
        let home = app.navigationBars.buttons["RemoteFiles"]
        if home.exists { home.tap() }
        openTransferFixture(in: app, server, inbox: true)
        if home.exists { home.tap() }
        let connected = { (name: String) in
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", name + ",", "Connected")).firstMatch
        }
        XCTAssertTrue(connected(Self.transferConnection).waitForExistence(timeout: 10), "The first server stays connected. " + app.debugDescription)
        XCTAssertTrue(connected(Self.inboxConnection).exists, app.debugDescription)
        attach("Two servers connected", of: app)
        // Going back to the first server needs no new connection, so its folder is there at once.
        let returned = Date()
        connected(Self.transferConnection).tap()
        let file = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "big.bin,")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10), app.debugDescription)
        print("REMOTEFILES_TRANSFER_RETURNED_IN \(Int(Date().timeIntervalSince(returned) * 1000)) ms")
        copyBigFileToInbox(in: app, answering: "Keep Both", overSecondConnection: true)
        let status = app.buttons["transfer-manager"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30), app.debugDescription)
        putAwayTransferBanner(covering: status); status.tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["From " + Self.transferConnection].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertFalse(finishTransfers(in: app, within: 480), "A copy between two connected servers needs no Retry.")
        attach("Copy between two servers finished", of: app)
        app.buttons["Done"].tap()
        if home.waitForExistence(timeout: 5) { home.tap() }
        XCTAssertTrue(connected(Self.transferConnection).waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(connected(Self.inboxConnection).exists, app.debugDescription)
        print("REMOTEFILES_TRANSFER_DONE")
    }

    /// Starts the copy and waits until the server has had time to take a good part of it.
    private func startCopyAndLetItRun(in app: XCUIApplication, _ server: TransferServer) -> XCUIElement {
        openTransferFixture(in: app, server)
        copyBigFileToInbox(in: app, answering: "Keep Both")
        let status = app.buttons["transfer-manager"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30), "The folder shows the transfer's progress. " + app.debugDescription)
        sleep(10)
        return status
    }
    /// On an iPad, iOS lays its banner for a transfer that may go on in the background across the top of the
    /// screen, over the folder's title and buttons, for as long as the transfer runs unless it is swiped
    /// away, and a tap on a button beneath it lands nowhere. A person swipes it up, and so does this: when
    /// what it is about to tap is there and has stayed unhittable for six seconds, and SpringBoard has a
    /// banner on screen. Anything else in the way is left for the journey's own checks to find.
    private func putAwayTransferBanner(covering element: XCUIElement) {
        let settled = Date().addingTimeInterval(6)
        while Date() < settled, !(element.exists && element.isHittable) { usleep(300_000) }
        guard element.exists, !element.isHittable else { return }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        guard springboard.debugDescription.contains("BannerNotification") else { return }
        let banner = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.035))
        banner.press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)),
                     withVelocity: .fast, thenHoldForDuration: 0)
        sleep(1)
        print("REMOTEFILES_BANNER_PUT_AWAY \(element.isHittable)")
    }
    /// Opens Transfers from wherever its button is and checks that the stopped copy kept its bytes.
    private func expectKeptBytes(in app: XCUIApplication, _ status: XCUIElement, after what: String) {
        XCTAssertTrue(status.waitForExistence(timeout: 30), "Transfers is offered after \(what). " + app.debugDescription)
        putAwayTransferBanner(covering: status); status.tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
        let kept = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Retry continues from there")).firstMatch
        XCTAssertTrue(kept.waitForExistence(timeout: 20), "What was sent before \(what) is kept for Retry. " + app.debugDescription)
        print("REMOTEFILES_TRANSFER_INTERRUPTED \(kept.label)")
        attach("Transfer kept after \(what)", of: app)
    }

    func testTransferStoppedByDisconnectKeepsItsBytesAndRetryContinuesIt() throws {
        try enabled()
        let server = try transferServer()
        let app = XCUIApplication.underTest()
        app.launch()
        let status = startCopyAndLetItRun(in: app, server)
        let actions = app.buttons["Folder actions"].firstMatch
        putAwayTransferBanner(covering: actions)
        let uncovered = Date().addingTimeInterval(30)
        while Date() < uncovered, !actions.isHittable { usleep(500_000) }
        XCTAssertTrue(actions.isHittable, "The folder's bar is on screen and uncovered. " + app.debugDescription)
        actions.tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 10), app.debugDescription)
        disconnect.tap()
        // With one server connected, Disconnect closes everything and goes Home.
        expectKeptBytes(in: app, status, after: "Disconnect")
        XCTAssertTrue(finishTransfers(in: app, within: 480), "Disconnect stops a transfer, so finishing it takes a Retry.")
        print("REMOTEFILES_TRANSFER_DONE")
    }

    func testTransferCutShortByAForceQuitIsKeptAndRetryContinuesIt() throws {
        try enabled()
        let server = try transferServer()
        let app = XCUIApplication.underTest()
        app.launch()
        _ = startCopyAndLetItRun(in: app, server)
        app.terminate()
        app.launch()
        expectKeptBytes(in: app, app.buttons["transfer-manager"].firstMatch, after: "a force quit")
        XCTAssertTrue(finishTransfers(in: app, within: 480), "A transfer the app was closed on takes a Retry.")
        print("REMOTEFILES_TRANSFER_DONE")
    }

    /// `REMOTEFILES_TRANSFER_PICK` names a file that Files shows under On My iPhone or On My iPad, inside the
    /// folder `REMOTEFILES_TRANSFER_PICK_FOLDER`. It is chosen in the system picker and uploaded to `inbox`.
    func testUploadFilesSendsAFileChosenInTheSystemPicker() throws {
        try enabled()
        let server = try transferServer()
        let env = ProcessInfo.processInfo.environment
        guard let name = env["REMOTEFILES_TRANSFER_PICK"], let folder = env["REMOTEFILES_TRANSFER_PICK_FOLDER"] else {
            throw XCTSkip("Needs a file Files can reach on this device.")
        }
        let app = XCUIApplication.underTest()
        app.launch()
        openTransferFixture(in: app, server, inbox: true)
        // The file must not be there already, or a row left by an earlier run would pass for this upload.
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
        let listed = app.collectionViews.buttons.firstMatch, empty = app.staticTexts["This folder is empty"]
        let loaded = Date().addingTimeInterval(30)
        while Date() < loaded, !listed.exists, !empty.exists { usleep(250_000) }
        XCTAssertTrue(listed.exists || empty.exists, "The folder's listing. " + app.debugDescription)
        XCTAssertFalse(row.waitForExistence(timeout: 3), "“\(name)” is already in the folder. Remove it on the server and run this again.")
        app.buttons["Folder actions"].firstMatch.tap()
        let upload = app.buttons["Upload Files…"]
        XCTAssertTrue(upload.waitForExistence(timeout: 10), app.debugDescription)
        upload.tap()
        // The picker opens wherever it was last. Browse, chosen until its top level shows, lists the locations.
        let device = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "On My iP")).firstMatch
        let browse = app.buttons["Browse"].firstMatch
        for _ in 0..<3 where !device.waitForExistence(timeout: 5) { if browse.exists { browse.tap() } }
        XCTAssertTrue(device.waitForExistence(timeout: 10), "The picker's locations. " + app.debugDescription)
        device.tap()
        let container = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", folder)).firstMatch
        XCTAssertTrue(container.waitForExistence(timeout: 15), "The folder holding the file. " + app.debugDescription)
        // A location with many folders lists this one at or below the foot of the screen, where a tap lands on
        // the picker's bar or on nothing, so its middle is brought clear of both edges first.
        let clear = app.frame.insetBy(dx: 0, dy: 90)
        func isClear(_ element: XCUIElement) -> Bool { clear.contains(CGPoint(x: element.frame.midX, y: element.frame.midY)) }
        let file = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", (name as NSString).deletingPathExtension)).firstMatch
        for _ in 0..<8 where !file.exists {
            if isClear(container) { container.tap(); _ = file.waitForExistence(timeout: 5) } else { app.swipeUp() }
        }
        XCTAssertTrue(file.waitForExistence(timeout: 15), "The file to send. " + app.debugDescription)
        for _ in 0..<4 where !isClear(file) { app.swipeUp() }
        file.tap()
        let open = app.buttons["Open"]
        if open.waitForExistence(timeout: 5), open.isEnabled { open.tap() }
        // The folder stays on screen and lists the file once it has arrived.
        XCTAssertTrue(row.waitForExistence(timeout: 120), "The uploaded file appears in the folder without a refresh. " + app.debugDescription)
        attach("Uploaded through the Files picker", of: app)
        print("REMOTEFILES_TRANSFER_DONE \(row.label)")
    }

    /// `REMOTEFILES_TRANSFER_PHOTO=1` says the photo library holds nothing private, as a simulator's doesn't:
    /// the first item the system picker shows is chosen and uploaded to `inbox`, which must be empty.
    func testUploadPhotosSendsAnItemChosenInTheSystemPicker() throws {
        try enabled()
        let server = try transferServer()
        guard ProcessInfo.processInfo.environment["REMOTEFILES_TRANSFER_PHOTO"] == "1" else {
            throw XCTSkip("Chooses a photo from the library, so it runs only where that is said to be harmless.")
        }
        let app = XCUIApplication.underTest()
        app.launch()
        openTransferFixture(in: app, server, inbox: true)
        let empty = app.staticTexts["This folder is empty"]
        XCTAssertTrue(empty.waitForExistence(timeout: 30), "The folder must be empty, so that the row that appears is this upload. " + app.debugDescription)
        app.buttons["Folder actions"].firstMatch.tap()
        let upload = app.buttons["Upload Photos…"]
        XCTAssertTrue(upload.waitForExistence(timeout: 10), app.debugDescription)
        upload.tap()
        // The picker is the system's own, in another process: its photos are the images of its grid, and it
        // may open with a banner about itself above them.
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "Photo,", "Video,")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 30), "The picker's photos. " + app.debugDescription)
        photo.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10) && done.isEnabled, "The picker takes the choice. " + app.debugDescription)
        done.tap()
        // A file's row reads "name, size · date". On iPad the library's rows are on screen as well, and
        // they are buttons in a list too, so any button would not do.
        let row = app.buttons.matching(NSPredicate(format: "label MATCHES %@", ".+, [0-9.,]+ (bytes|KB|MB|GB) · .+")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 120), "The photo appears in the folder without a refresh. " + app.debugDescription)
        XCTAssertFalse(empty.exists, app.debugDescription)
        attach("Uploaded through the photo picker", of: app)
        print("REMOTEFILES_TRANSFER_DONE \(row.label)")
    }

    /// `REMOTEFILES_TRANSFER_LOCK=1` says the device has no passcode, as a simulator hasn't, so that it can be
    /// woken again: a copy is left running while the device is locked for 30 seconds, and then goes on or has
    /// stopped and is finished by Retry. `REMOTEFILES_TRANSFER_LOCK=leave` is for a device with a passcode:
    /// the copy is started, the device is locked and left locked, and whether the copy went on is read on
    /// the server.
    func testTransferLeftWhileTheDeviceIsLockedGoesOnOrStopsAndCanBeFinished() throws {
        try enabled()
        let server = try transferServer()
        let mode = ProcessInfo.processInfo.environment["REMOTEFILES_TRANSFER_LOCK"]
        guard mode == "1" || mode == "leave" else {
            throw XCTSkip("Locks the device, which this test can only undo where there is no passcode.")
        }
        let app = XCUIApplication.underTest()
        app.launch()
        let status = startCopyAndLetItRun(in: app, server)
        // XCTest has no public way to press the side button.
        let lock = NSSelectorFromString("pressLockButton")
        XCUIDevice.shared.perform(lock)
        if mode == "leave" {
            print("REMOTEFILES_LOCKED_AND_LEFT")
            sleep(75)
            return
        }
        sleep(30)
        XCUIDevice.shared.perform(lock)
        sleep(1)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(status.waitForExistence(timeout: 30), app.debugDescription)
        putAwayTransferBanner(covering: status); status.tap()
        XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
        attach("Transfers after thirty seconds locked", of: app)
        let retried = finishTransfers(in: app, within: 480)
        print("REMOTEFILES_LOCKED=\(retried ? "stopped and finished by Retry" : "went on")")
    }

    /// After the copy a journey started and left, with the app away or the device locked
    /// (`REMOTEFILES_TRANSFER_LOCK=leave`): it is listed as finished, and still is once the app has been
    /// closed and opened again, so the list was saved. `REMOTEFILES_TRANSFER_EXPECT` is the name that copy
    /// has on the server, `big 2.bin` say, which is the name its row shows once it is finished.
    func testEveryTransferIsListedAsFinishedAndStaysSoAfterARelaunch() throws {
        try enabled()
        guard let expected = ProcessInfo.processInfo.environment["REMOTEFILES_TRANSFER_EXPECT"], !expected.isEmpty else {
            throw XCTSkip("Needs the name the server shows for the copy the journey before this one left.")
        }
        let app = XCUIApplication.underTest()
        app.activate()
        var returned: [String] = []
        for relaunched in [false, true] {
            if relaunched { app.terminate(); app.launch() }
            let status = app.buttons["transfer-manager"].firstMatch
            XCTAssertTrue(status.waitForExistence(timeout: 30), "Transfers is offered. " + app.debugDescription)
            putAwayTransferBanner(covering: status); status.tap()
            XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", " · ")).firstMatch.waitForExistence(timeout: 10),
                          "A transfer is listed. " + app.debugDescription)
            // The journey before this one emptied the list and then started one copy, so that copy is the
            // one row, under the name it was given on the server: a list without it, or with it stopped or
            // asking about a taken name, or with some other finished transfer in its place, fails here.
            let rows = transferRows(in: app)
            XCTAssertTrue(Self.isTheOneFinished(rows), "The one transfer is listed as finished: \(rows)")
            XCTAssertTrue(app.staticTexts[expected].exists, "It is “\(expected)”. " + app.debugDescription)
            if relaunched { XCTAssertEqual(rows, returned) } else { returned = rows }
            attach(relaunched ? "Transfers after a relaunch" : "Transfers on return", of: app)
            app.buttons["Done"].tap()
        }
        print("REMOTEFILES_TRANSFER_DONE \(returned)")
    }

    /// `REMOTEFILES_TRANSFER_DRAG` names a file Files shows under On My iPad inside `REMOTEFILES_TRANSFER_PICK_FOLDER`.
    /// On an iPad set to windowed apps, Files and the app are put one above the other and the file is dragged
    /// from Files onto the folder on screen, which must not hold it yet.
    func testAFileDraggedFromFilesIsUploadedToTheFolderOnScreen() throws {
        try enabled()
        let server = try transferServer()
        let env = ProcessInfo.processInfo.environment
        guard let name = env["REMOTEFILES_TRANSFER_DRAG"], let container = env["REMOTEFILES_TRANSFER_PICK_FOLDER"] else {
            throw XCTSkip("Needs a file Files can reach on this iPad.")
        }
        let app = XCUIApplication.underTest()
        app.launch()
        openTransferFixture(in: app, server, inbox: true)
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
        XCTAssertFalse(row.waitForExistence(timeout: 5), "“\(name)” is already in the folder. Remove it on the server and run this again.")
        // The app fills the screen now, so its frame is the screen's, the way round the iPad is held.
        let screen = app.frame
        let folder = app.otherElements["workspace-folder"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10), app.debugDescription)
        let list = folder.frame
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        // Started afresh: a Files window left open can still list a folder as it was before the app that
        // owns it was removed and installed again, and a file dragged from that list has nothing behind it.
        files.terminate()
        files.activate()
        /// A point on the screen, reached through Files, whose window is the one in front.
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            files.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x - files.frame.minX, dy: y - files.frame.minY))
        }
        // Files opens wherever it was last, which can be a preview of a file: close that, then go to
        // On My iPad and the folder that holds the file.
        let preview = files.buttons["QLOverlayDoneButtonAccessibilityIdentifier"].firstMatch
        if preview.waitForExistence(timeout: 3) { preview.tap() }
        // An earlier run leaves Files as a window low on the screen, its lower part off it: raise it, so
        // that what it lists can be reached.
        let left = files.windows.firstMatch.frame
        if left.height < screen.height * 0.9, left.maxY > screen.maxY + 10 {
            point(left.minX + 150, left.minY + 16)
                .press(forDuration: 0.3, thenDragTo: point(left.minX + 150, max(screen.minY + 40, screen.maxY - left.height) + 16))
            sleep(2)
        }
        let source = files.cells.matching(NSPredicate(format: "label BEGINSWITH %@", (name as NSString).deletingPathExtension)).firstMatch
        if !source.waitForExistence(timeout: 5) {
            let device = files.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "On My iP")).firstMatch
            let browse = files.buttons["Browse"].firstMatch
            for _ in 0..<3 where !device.waitForExistence(timeout: 5) { if browse.exists { browse.tap() } }
            XCTAssertTrue(device.waitForExistence(timeout: 10), "Files' locations. " + files.debugDescription)
            device.tap()
            let folderCell = files.cells.matching(NSPredicate(format: "label BEGINSWITH %@", container)).firstMatch
            // Tapped only where its middle is clear of the bars at the top and foot of the screen.
            let clear = screen.insetBy(dx: 0, dy: 90)
            for _ in 0..<8 where !source.exists {
                if folderCell.exists, clear.contains(CGPoint(x: folderCell.frame.midX, y: folderCell.frame.midY)) {
                    folderCell.tap(); _ = source.waitForExistence(timeout: 5)
                } else { files.swipeUp() }
            }
        }
        XCTAssertTrue(source.waitForExistence(timeout: 15), "The file to drag. " + files.debugDescription)
        // Files becomes a window over the lower part of the screen, leaving the folder's list in view above it:
        // its corner handle is dragged in, as an iPad set to windowed apps allows, and its top strip down.
        var window = files.windows.firstMatch.frame
        if window.height > screen.height * 0.9 {
            point(screen.maxX - 12, screen.maxY - 12).press(forDuration: 0.3, thenDragTo: point(screen.maxX - 60, screen.minY + screen.height * 0.6))
            sleep(2)
            window = files.windows.firstMatch.frame
        }
        XCTAssertLessThan(window.height, screen.height * 0.9, "Files' window must shrink, as on an iPad set to windowed apps. \(window)")
        let top = list.minY + 230
        if window.minY < top - 20 {
            point(window.minX + 150, window.minY + 16).press(forDuration: 0.3, thenDragTo: point(window.minX + 150, top + 16))
            sleep(2)
            window = files.windows.firstMatch.frame
        }
        XCTAssertGreaterThan(window.minY, list.minY + 120, "The folder's list must show above Files. \(window) \(list)")
        XCTAssertLessThan(source.frame.midY, screen.maxY - 10, "The file must be on screen to be picked up. \(source.frame)")
        // Onto a row where the folder has one in reach, which is where a file dropped on a folder usually
        // lands and is not the same thing to the list as the empty space below its rows.
        let rows = app.buttons.matching(NSPredicate(format: "label MATCHES %@", ".+, [0-9.,]+ (bytes|KB|MB|GB) · .+")).allElementsBoundByIndex
            .map(\.frame).filter { list.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0.maxY < window.minY - 10 }
        let target = rows.last.map { point($0.midX, $0.midY) } ?? point(list.midX, min(list.minY + 160, window.minY - 40))
        print("REMOTEFILES_DRAG onto \(rows.isEmpty ? "the empty list" : "a row, of \(rows.count) in reach") screen \(screen) files \(window) list \(list) source \(source.frame)")
        attach("Before the drag", of: files)
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 1.2, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 1.0)
        app.activate()
        XCTAssertTrue(row.waitForExistence(timeout: 120), "The dropped file appears in the folder. " + app.debugDescription)
        attach("Dropped file in the folder", of: app)
        print("REMOTEFILES_TRANSFER_DONE \(row.label)")
    }
}
