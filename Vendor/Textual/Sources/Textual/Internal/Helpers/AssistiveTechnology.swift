import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Technologies that read or reach the whole document. While one is on, parts away from the screen stay in place.
@MainActor enum AssistiveTechnology {
  static var isActive: Bool {
    #if os(iOS)
    UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning ||
      UIAccessibility.isSpeakScreenEnabled || UIAccessibility.isAssistiveTouchRunning
    #else
    false
    #endif
  }
}

extension View {
  /// Updates `isActive` whenever one of the technologies in ``AssistiveTechnology`` is turned on or off.
  func trackingAssistiveTechnology(_ isActive: Binding<Bool>) -> some View {
    #if os(iOS)
    onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)
      .merge(with: NotificationCenter.default.publisher(for: UIAccessibility.switchControlStatusDidChangeNotification),
             NotificationCenter.default.publisher(for: UIAccessibility.speakScreenStatusDidChangeNotification),
             NotificationCenter.default.publisher(for: UIAccessibility.assistiveTouchStatusDidChangeNotification))) { _ in
      isActive.wrappedValue = AssistiveTechnology.isActive
    }
    #else
    self
    #endif
  }
}
