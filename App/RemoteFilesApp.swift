import SwiftUI
import RemoteFilesUI

@main
struct RemoteFilesApp: App {
    @UIApplicationDelegateAdaptor(RemoteFilesAppDelegate.self) private var appDelegate
    init() { XCTestAnimationCount.repair() }
    var body: some Scene {
        WindowGroup { RemoteFilesRootView() }
            .commands { RemoteFilesCommands() }
    }
}
