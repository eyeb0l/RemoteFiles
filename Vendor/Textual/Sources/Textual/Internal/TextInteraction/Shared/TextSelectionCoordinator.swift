import SwiftUI

// MARK: - Overview
//
// `TextSelectionCoordinator` ensures there’s at most one active selection across a view subtree.
//
// Selection can be driven by multiple independent overlays. For example, `Overflow`-backed
// scrollable regions install their own interaction views so selection works locally inside the
// scroll view, while the surrounding content can still be selectable.
//
// Each `TextSelectionModel` registers with a shared coordinator. When one model becomes selected,
// the coordinator clears selection in the others, preventing multiple active selections across
// local and non-scrollable regions.

#if TEXTUAL_ENABLE_TEXT_SELECTION
  @Observable
  final class TextSelectionCoordinator {
    // RemoteFiles: models register from UIKit representable updates, in the middle of SwiftUI
    // updates. When this list was observed, a registration could fire an Overflow's one-shot
    // observation during an update; SwiftUI dropped that invalidation, so the later deselection
    // went unobserved and the offscreen region never retired. Only the flag below is observed.
    @ObservationIgnored private var models: [WeakBox<TextSelectionModel>] = []

    /// Whether any registered model has a selection. Changes only when a selection starts or ends.
    private(set) var hasActiveSelection = false

    func register(_ model: TextSelectionModel) {
      models.append(WeakBox(model))
      compact()
      selectionDidChange()
    }

    /// Forgets a model that moved to another coordinator, so its selection stops counting here.
    func unregister(_ model: TextSelectionModel) {
      models.removeAll { $0.wrapped == nil || $0.wrapped === model }
      selectionDidChange()
    }

    func modelDidSelectText(_ model: TextSelectionModel) {
      // Clear selection in the other models
      for weakModel in models where weakModel.wrapped !== model {
        weakModel.wrapped?.selectedRange = nil
      }
      compact()
      group?.clear(except: self)
    }

    // RemoteFiles: the other fragments of one document, each with a coordinator of its own.
    @ObservationIgnored weak var group: StructuredText.SelectionGroup?

    /// Ends every selection among this coordinator's models.
    func clear() {
      for weakModel in models where weakModel.wrapped?.selectedRange != nil { weakModel.wrapped?.selectedRange = nil }
    }

    /// A tap put a selection away here; it puts away those in the document's other fragments too.
    func selectionDismissed() {
      group?.clear(except: self)
    }

    /// Recomputes the observed flag after a registered model's selection changes or it is released.
    func selectionDidChange() {
      let active = models.contains { $0.wrapped?.selectedRange != nil }
      if active != hasActiveSelection { hasActiveSelection = active }
      if !active, !selectionEndWaiters.isEmpty {
        // Released in bulk, so many waiting regions cost one pass rather than one scan each.
        let waiters = selectionEndWaiters.values
        selectionEndWaiters.removeAll()
        waiters.forEach { $0.resume() }
      }
    }

    // RemoteFiles: an offscreen Overflow region kept mounted for a selection must not depend only on
    // SwiftUI restarting its retention task when the flag changes; see `selectionEnded()`.
    @ObservationIgnored private var selectionEndWaiters: [ObjectIdentifier: SelectionEndWaiter] = [:]

    /// Waits not yet released by a deselection or cancellation.
    var pendingSelectionEndWaits: Int { selectionEndWaiters.count }

    /// Returns once no registered model has a selection, or once the calling task is cancelled.
    @MainActor func selectionEnded() async {
      guard hasActiveSelection else { return }
      let waiter = SelectionEndWaiter()
      selectionEndWaiters[ObjectIdentifier(waiter)] = waiter
      await withTaskCancellationHandler {
        await withCheckedContinuation { waiter.install($0) }
      } onCancel: {
        waiter.resume()
      }
      selectionEndWaiters[ObjectIdentifier(waiter)] = nil
    }

    private func compact() {
      models.removeAll {
        $0.wrapped == nil
      }
    }
  }
#endif

#if TEXTUAL_ENABLE_TEXT_SELECTION
  /// Resumes its waiting task once, whether the selection ends or the task is cancelled first.
  private final class SelectionEndWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false

    func install(_ continuation: CheckedContinuation<Void, Never>) {
      lock.lock()
      if resumed {
        lock.unlock()
        continuation.resume()
      } else {
        self.continuation = continuation
        lock.unlock()
      }
    }

    func resume() {
      lock.lock()
      resumed = true
      let continuation = continuation
      self.continuation = nil
      lock.unlock()
      continuation?.resume()
    }
  }
#endif

extension StructuredText {
  /// Whether a fragment of a longer document has text selected, so that the container laying the
  /// fragments out can keep that one when it would otherwise let its views go.
  ///
  /// Reported only inside ``TextualNamespace/structuredTextFragment(_:)``.
  public struct SelectionKey: PreferenceKey {
    public static let defaultValue = false

    public static func reduce(value: inout Bool, nextValue: () -> Bool) {
      value = value || nextValue()
    }
  }
}

extension StructuredText {
  /// The fragments of one document, each of which keeps its selection apart from the others'.
  /// With a group, a selection begun in one fragment, or a tap that puts one away, ends the
  /// selection in the rest, as it does between the regions of a single fragment.
  ///
  /// Supplied with ``TextualNamespace/structuredTextSelectionGroup(_:)``.
  public final class SelectionGroup {
    public init() {}

    #if TEXTUAL_ENABLE_TEXT_SELECTION
      private var members: [WeakBox<TextSelectionCoordinator>] = []

      func join(_ coordinator: TextSelectionCoordinator) {
        members.removeAll { $0.wrapped == nil || $0.wrapped === coordinator }
        members.append(WeakBox(coordinator))
      }

      func clear(except coordinator: TextSelectionCoordinator) {
        for member in members where member.wrapped !== coordinator { member.wrapped?.clear() }
      }
    #endif
  }
}

extension EnvironmentValues {
  @Entry var structuredTextSelectionGroup: StructuredText.SelectionGroup? = nil
}

extension TextualNamespace where Base: View {
  /// Has the structured text fragments in this view end one another's selections.
  public func structuredTextSelectionGroup(_ group: StructuredText.SelectionGroup?) -> some View {
    base.environment(\.structuredTextSelectionGroup, group)
  }
}

struct TextSelectionCoordination: ViewModifier {
  #if TEXTUAL_ENABLE_TEXT_SELECTION
    @State private var coordinator = TextSelectionCoordinator()
    @Environment(\.structuredTextFragment) private var fragment
    @Environment(\.structuredTextSelectionGroup) private var group
  #endif

  func body(content: Content) -> some View {
    #if TEXTUAL_ENABLE_TEXT_SELECTION
      content.environment(coordinator)
        // RemoteFiles: an ordinary document never reads the flag, so it observes nothing here.
        .preference(
          key: StructuredText.SelectionKey.self,
          value: fragment != nil && coordinator.hasActiveSelection)
        .onChange(of: group.map(ObjectIdentifier.init), initial: true) {
          coordinator.group = group
          group?.join(coordinator)
        }
    #else
      content
    #endif
  }
}
