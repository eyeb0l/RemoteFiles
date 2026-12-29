import UIKit

/// Keeps XCTest's count of running animations right, so a UI test never waits a minute at every step.
///
/// Before each step XCTest waits for its count to reach zero: it adds one when UIKit hears that an
/// animation started and takes one off when it hears that one stopped. Core Animation occasionally
/// reports the start twice, but the stop once, for a view removed as its animation begins. The count
/// then stays above zero until the app quits, so an animation freed with a stop missing is counted as
/// stopped here. See "Idle waits, one animation started twice" in docs/CI_HISTORY.md.
enum XCTestAnimationCount {
    /// Call before the first animation. Does nothing in Release builds.
    static func repair() {
        #if DEBUG
        guard let block = NSClassFromString("UIViewAnimationState"),
              let started = class_getInstanceMethod(block, NSSelectorFromString("animationDidStart:")),
              let stopped = class_getInstanceMethod(block, NSSelectorFromString("animationDidStop:finished:")) else { return }

        typealias Started = @convention(c) (NSObject, Selector, NSObject?) -> Void
        let start = unsafeBitCast(method_getImplementation(started), to: Started.self)
        let onStart: @convention(block) (NSObject, NSObject?) -> Void = { block, animation in
            start(block, method_getName(started), animation)
            Balance.add(1, to: animation)
        }
        method_setImplementation(started, imp_implementationWithBlock(onStart))

        typealias Stopped = @convention(c) (NSObject, Selector, NSObject?, Bool) -> Void
        let stop = unsafeBitCast(method_getImplementation(stopped), to: Stopped.self)
        let onStop: @convention(block) (NSObject, NSObject?, Bool) -> Void = { block, animation, finished in
            stop(block, method_getName(stopped), animation, finished)
            Balance.add(-1, to: animation)
        }
        method_setImplementation(stopped, imp_implementationWithBlock(onStop))
        #endif
    }

    #if DEBUG
    /// One animation's starts less its stops, freed with it. An animation shared by several layers
    /// starts and stops once for each.
    private final class Balance {
        private static var key: UInt8 = 0
        private var running = 0

        /// UIKit passes no animation for the springs it runs itself, and `NSNull` as a full-screen video
        /// closes. XCTest leaves paused animations out of its count.
        static func add(_ change: Int, to object: NSObject?) {
            guard let animation = object as? CAAnimation, animation.speed != 0 else { return }
            let balance = objc_getAssociatedObject(animation, &key) as? Balance ?? Balance()
            objc_setAssociatedObject(animation, &key, balance, .OBJC_ASSOCIATION_RETAIN)
            balance.running += change
        }

        /// XCTest loads into the app after the app's `init`, so its class is looked up here.
        deinit {
            guard running > 0, let counter = NSClassFromString("XCTAnimationsIdleNotifier") as? NSObject.Type else { return }
            NSLog("XCTEST ANIMATION COUNT: %d never reported stopping", running)
            for _ in 0..<running { counter.perform(NSSelectorFromString("animationDidStop")) }
        }
    }
    #endif
}
