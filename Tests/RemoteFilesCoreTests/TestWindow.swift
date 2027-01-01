#if os(iOS)
import SwiftUI
import UIKit
import XCTest

/// A window over the test host's own. A test with a folder of its own closes it with `defer`: by the time
/// a teardown block runs the folder is gone, and a view still on screen can go on using it.
@MainActor final class TestWindow: UIWindow {
    private weak var previous: UIWindow?

    /// The window fills the screen unless given a width or height.
    static func show(_ root: UIViewController, width: CGFloat? = nil, height: CGFloat? = nil) throws -> TestWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = TestWindow(windowScene: scene)
        window.previous = scene.windows.first { $0.isKeyWindow }
        window.frame.size = CGSize(width: width ?? window.frame.width, height: height ?? window.frame.height)
        window.rootViewController = root
        window.makeKeyAndVisible()
        return window
    }
    static func show(_ view: some View, width: CGFloat? = nil, height: CGFloat? = nil) throws -> TestWindow {
        try show(UIHostingController(rootView: view), width: width, height: height)
    }

    /// Lets go of what it showed and makes the window that was key before it key again.
    func close() {
        isHidden = true
        rootViewController = nil
        previous?.makeKey()
    }
}

extension XCTestCase {
    /// SwiftUI describes its views only once something asks as a UI test does. It stops again after this test.
    @MainActor func describeViews() throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
            ?? dlopen((ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? "") + "/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        let set = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        let before = get()
        set(1)
        addTeardownBlock { set(before) }
    }
}

extension UIView {
    /// What VoiceOver can reach in the view.
    var spoken: [NSObject] {
        func reach(_ object: NSObject, _ depth: Int) -> [NSObject] {
            if object.isAccessibilityElement { return [object] }
            guard depth < 50 else { return [] }
            let elements = (object.accessibilityElements ?? []).compactMap { $0 as? NSObject }
            return (elements + ((object as? UIView)?.subviews ?? [])).flatMap { reach($0, depth + 1) }
        }
        return reach(self, 0)
    }

    /// This view and all those below it, depth first.
    var subtree: [UIView] { [self] + subviews.flatMap(\.subtree) }

    /// The views of one type in `subtree`.
    func views<T: UIView>(_ type: T.Type) -> [T] { subtree.compactMap { $0 as? T } }
}
#endif
