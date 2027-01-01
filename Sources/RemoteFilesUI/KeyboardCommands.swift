#if os(iOS)
import SwiftUI
import UIKit

/// Focused values hold closures, which SwiftUI can only compare byte by byte: a new closure on
/// every render looks like a new value and re-renders the publisher without end. Each action set
/// is therefore equal when its context, titles and available actions are. The closures act on
/// `@State` storage and stable models, so an equal older copy still acts on the current state.
private func available(_ actions: [(() -> Void)?]) -> [Bool] { actions.map { $0 != nil } }

/// What the visible reader can do from the menu bar or a hardware keyboard. A nil action is
/// unavailable, so its menu item is disabled and its shortcut does nothing.
struct ReaderCommandActions: Equatable {
    /// Identifies the document the closures act on.
    var context: String
    var refresh: (() -> Void)?
    var find: (() -> Void)?
    var findNext: (() -> Void)?
    var findPrevious: (() -> Void)?
    var headings: (() -> Void)?
    var headingsTitle = "Headings…"
    var toggleSource: (() -> Void)?
    /// Closes an open Find bar, whether or not its field has focus.
    var closeFind: (() -> Void)?
    /// Opens the text on screen in the editor.
    var edit: (() -> Void)?
    /// Shows only the text, or brings the bars back.
    var toggleFullScreen: (() -> Void)?
    var showsSource = false
    var isFullScreen = false
    /// What Escape does: closes Find if it is open, and otherwise leaves full screen.
    var escape: (() -> Void)? { closeFind ?? (isFullScreen ? toggleFullScreen : nil) }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context && lhs.headingsTitle == rhs.headingsTitle && lhs.showsSource == rhs.showsSource && lhs.isFullScreen == rhs.isFullScreen
            && available([lhs.refresh, lhs.find, lhs.findNext, lhs.findPrevious, lhs.headings, lhs.toggleSource, lhs.closeFind, lhs.edit, lhs.toggleFullScreen])
            == available([rhs.refresh, rhs.find, rhs.findNext, rhs.findPrevious, rhs.headings, rhs.toggleSource, rhs.closeFind, rhs.edit, rhs.toggleFullScreen])
    }
}

enum FolderFileCommand: CaseIterable {
    case selectAll, newFolder, upload, download, rename, delete, copyPath, transfers
}

/// What the visible folder can do from the menu bar or a hardware keyboard.
struct FolderCommandActions: Equatable {
    /// Identifies the folder the closures act on.
    var context: String
    var refresh: () -> Void
    var search: () -> Void
    var toggleHidden: () -> Void
    var showsHidden: Bool
    var enclosingFolder: (() -> Void)?
    /// Moves the keyboard selection through the rows on screen: +1 is down, -1 is up.
    var moveSelection: ((Int) -> Void)?
    /// Opens the selected row, as tapping it would.
    var openSelection: (() -> Void)?
    var cancelSelection: (() -> Void)?
    var fileCommands: Set<FolderFileCommand> = []
    var performFileCommand: ((FolderFileCommand) -> Void)?
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context && lhs.showsHidden == rhs.showsHidden
            && lhs.fileCommands == rhs.fileCommands
            && available([lhs.enclosingFolder, lhs.openSelection, lhs.cancelSelection])
            == available([rhs.enclosingFolder, rhs.openSelection, rhs.cancelSelection])
            && (lhs.moveSelection == nil) == (rhs.moveSelection == nil)
    }
}

/// Back, and the library's own destinations, for whichever navigation is in front.
struct NavigationCommandActions: Equatable {
    /// Identifies the navigation the closures act on.
    var context: String
    var back: (() -> Void)?
    var downloads: (() -> Void)?
    var offlineFiles: (() -> Void)?
    var quickOpen: (() -> Void)?
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context
            && available([lhs.back, lhs.downloads, lhs.offlineFiles, lhs.quickOpen]) == available([rhs.back, rhs.downloads, rhs.offlineFiles, rhs.quickOpen])
    }
}

/// Each value is published by at most one view at a time: the reader, folder or navigation that
/// is in front. Views covered by a stacked view or a library sheet publish nil.
extension FocusedValues {
    @Entry var readerCommands: ReaderCommandActions?
    @Entry var folderCommands: FolderCommandActions?
    @Entry var navigationCommands: NavigationCommandActions?
}

extension FocusedValues {
    /// Set by sheets and full-screen covers a reader or folder presents itself.
    @Entry var keyboardCommandsCovered: Bool?
    /// Published by the editor, which covers the reader and its commands.
    @Entry var editorFullScreen: FullScreenCommand?
    @Entry var keyboardWindow: KeyboardWindowReference?
}

extension View {
    /// Marks a sheet or cover presented from a reader or folder. While it shows, the reader,
    /// folder and navigation beneath ignore shortcuts, since they stay published behind it.
    func coversKeyboardCommands() -> some View { focusedSceneValue(\.keyboardCommandsCovered, true) }
}

/// Hardware-keyboard shortcuts, listed in the iPad menu bar and the ⌘ shortcut overlay.
public struct RemoteFilesCommands: Commands {
    @FocusedValue(\.readerCommands) private var publishedReader
    @FocusedValue(\.folderCommands) private var publishedFolder
    @FocusedValue(\.navigationCommands) private var publishedNavigation
    @FocusedValue(\.keyboardCommandsCovered) private var covered
    @FocusedValue(\.keyboardWindow) private var window
    @FocusedValue(\.editorFullScreen) private var editorFullScreen
    @ObservedObject private var keys = PlainKeyCommands.shared
    private var reader: ReaderCommandActions? {
        covered == true ? nil : keys.offlineFilesShows ? keys.frontmostOfflineReader : publishedReader
    }
    /// The reader's full screen, or the editor's in front of it.
    private var fullScreen: FullScreenCommand? {
        if let reader, let toggle = reader.toggleFullScreen { return FullScreenCommand(isOn: reader.isFullScreen, toggle: toggle) }
        return editorFullScreen
    }
    private var folder: FolderCommandActions? { keys.frontmostFolder(publishedFolder, covered: covered) }
    private var navigation: NavigationCommandActions? {
        guard covered != true else { return nil }
        return keys.offlineFilesShows
            ? NavigationCommandActions(context: "offline", back: keys.frontmostOfflineBack)
            : publishedNavigation
    }
    public init() {}

    private func fileButton(_ command: FolderFileCommand, _ title: LocalizedStringKey, _ image: String,
                            _ key: KeyEquivalent, _ modifiers: EventModifiers) -> some View {
        let enabled = folder?.fileCommands.contains(command) == true && keys.allowsFileCommands
        return Button(title, systemImage: image) { keys.performFileCommand(command) }
            // Leave the shortcut itself (including Underline and Delete to Beginning of Line)
            // with the text system while editing.
            .keyboardShortcut(enabled ? KeyboardShortcut(key, modifiers: modifiers) : nil)
            .disabled(!enabled)
    }

    public var body: some Commands {
        // On Mac, each scene can retain a key UIWindow. Scene focus, rather than the last
        // didBecomeKey notification, identifies the window whose menus are being built.
        let _ = window?.window?.rootViewController.map { keys.attach($0) }
        // Find, Find Next and Find Previous are the system's own Edit › Find items (⌘F, ⌘G, ⇧⌘G);
        // RemoteFilesAppDelegate answers them for this reader, or for Offline Files' while its sheet is in front.
        let _ = SystemFindRouter.shared.reader = reader
        // Escape, Up, Down and Return are UIKit key commands instead; see PlainKeyCommands.
        let _ = PlainKeyCommands.shared.folder = folder
        let _ = PlainKeyCommands.shared.closeFind = reader?.escape
        let _ = keys.escape.title = reader?.escape == nil && folder?.cancelSelection != nil ? "Cancel Selection"
            : reader?.closeFind == nil && reader?.isFullScreen == true ? "Exit Full Screen" : "Close Find"
        // Edit › Select All already owns ⌘A. The app delegate answers selectAll: only when
        // the folder can take it, leaving text selection to the responder ahead of it.
        CommandGroup(after: .newItem) {
            fileButton(.newFolder, "New Folder…", "folder.badge.plus", "n", [.command, .shift])
            fileButton(.upload, "Upload Files…", "arrow.up.doc", "u", .command)
            fileButton(.download, "Download", "arrow.down.circle", "d", [.command, .option])
            Divider()
            // ⌘R and ⇧⌘R refresh the document and folder. Return opens the focused row.
            fileButton(.rename, "Rename…", "pencil", "r", [.command, .option])
            fileButton(.delete, "Delete…", "trash", .delete, .command)
            fileButton(.copyPath, "Copy Path", "doc.on.doc", "c", [.command, .option])
        }
        CommandGroup(after: .textEditing) {
            Button("Search Folder", systemImage: "folder.badge.questionmark") { folder?.search() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(folder == nil)
            // Not ⌘E: that key is the system's Use Selection for Find, and UIKit drops a command that asks for it.
            Button("Edit Document", systemImage: "square.and.pencil") { reader?.edit?() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(reader?.edit == nil)
        }
        CommandGroup(after: .toolbar) {
            Button(reader?.showsSource == true ? "Show Rendered" : "Show Source", systemImage: "chevron.left.forwardslash.chevron.right") { reader?.toggleSource?() }
                .keyboardShortcut("u", modifiers: [.command, .option])
                .disabled(reader?.toggleSource == nil)
            Button(fullScreen?.isOn == true ? "Exit Full Screen" : "Enter Full Screen",
                   systemImage: fullScreen?.isOn == true ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") { fullScreen?.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .control])
                .disabled(fullScreen == nil)
            Button(folder?.showsHidden == true ? "Hide Hidden Files" : "Show Hidden Files", systemImage: "eye") { folder?.toggleHidden() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(folder == nil)
            Divider()
            Button("Refresh Document", systemImage: "arrow.clockwise") { reader?.refresh?() }
                .keyboardShortcut("r")
                .disabled(reader?.refresh == nil)
            Button("Refresh Folder", systemImage: "arrow.clockwise") { folder?.refresh() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(folder == nil)
        }
        CommandMenu("Go") {
            Button("Quick Open…", systemImage: "magnifyingglass") { navigation?.quickOpen?() }
                .keyboardShortcut("p").disabled(navigation?.quickOpen == nil)
            Button("Back", systemImage: "chevron.left") { navigation?.back?() }
                .keyboardShortcut("[")
                .disabled(navigation?.back == nil)
            Button("Enclosing Folder", systemImage: "arrow.up") { folder?.enclosingFolder?() }
                .keyboardShortcut(.upArrow)
                .disabled(folder?.enclosingFolder == nil)
            Button(reader?.headingsTitle ?? "Headings…", systemImage: "list.bullet.indent") { reader?.headings?() }
                .keyboardShortcut("j", modifiers: [.command, .shift])
                .disabled(reader?.headings == nil)
            Divider()
            Button("Downloads", systemImage: "arrow.down.circle") { navigation?.downloads?() }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(navigation?.downloads == nil)
            fileButton(.transfers, "Transfers", "arrow.up.arrow.down", "t", [.command, .shift])
            Button("Offline Files", systemImage: "pin") { navigation?.offlineFiles?() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(navigation?.offlineFiles == nil)
        }
    }
}

/// The reader the system Find items act on: the commands' focused value, kept here because the
/// app delegate that answers those items is outside SwiftUI's view hierarchy.
@MainActor final class SystemFindRouter {
    static let shared = SystemFindRouter()
    var reader: ReaderCommandActions?
}

/// Keys without modifiers: Escape closes Find, Up and Down move the folder's keyboard selection,
/// and Return opens it. They are UIKit key commands on the scene's root view controller rather
/// than menu commands, for two reasons. On iPad the focus engine takes arrow keys before any menu
/// command, to focus the library sidebar, so these ask for priority over system behaviour. And
/// each decides as its key arrives whether to act (see `RemoteFilesAppDelegate.responds(to:)`);
/// declining passes the key on, so text fields being edited, items focused with Tab, and alerts,
/// menus, pickers or sheets presented over the content keep their keys. Their titles list them in
/// the ⌘ overlay.
@MainActor final class PlainKeyCommands: NSObject, ObservableObject {
    static let shared = PlainKeyCommands()
    private weak var root: UIViewController?
    /// Each Offline Files presentation owns its reader and navigation actions. Other windows
    /// can remain key on Mac, so neither presentation discovery nor actions may be global.
    private struct OfflineSession {
        weak var controller: UIViewController?
        var back: (() -> Void)?
        var readers: [UUID: ReaderCommandActions] = [:]
    }
    private var offlineSessions: [UUID: OfflineSession] = [:]
    private var activeOfflineSession: OfflineSession? {
        guard let root else { return nil }
        return offlineSessions.values.first {
            $0.controller?.viewIfLoaded?.window?.rootViewController === root
        }
    }
    var offlineFilesShows: Bool { activeOfflineSession != nil }
    var offlineReader: ReaderCommandActions? { activeOfflineSession?.readers.values.first }

    func setOfflineBack(_ action: (() -> Void)?, in scope: UUID) {
        objectWillChange.send()
        offlineSessions[scope, default: OfflineSession()].back = action
    }
    func setOfflineReader(_ reader: UUID, _ commands: ReaderCommandActions?, in scope: UUID) {
        // A disappearing reader can report nil after its presentation has been dismantled.
        guard commands != nil || offlineSessions[scope] != nil else { return }
        objectWillChange.send()
        offlineSessions[scope, default: OfflineSession()].readers[reader] = commands
        installOnOfflineFiles()
    }
    /// Called from the sheet's own UIKit hierarchy, after presentation attaches it to a window.
    func attachOfflineFiles(_ controller: UIViewController, in scope: UUID) {
        guard offlineSessions[scope]?.controller !== controller else { return }
        objectWillChange.send()
        if let previous = offlineSessions[scope]?.controller { removeOfflineKeys(from: previous) }
        offlineSessions[scope, default: OfflineSession()].controller = controller
        installOnOfflineFiles()
    }
    func removeOfflineFiles(_ scope: UUID) {
        objectWillChange.send()
        if let controller = offlineSessions.removeValue(forKey: scope)?.controller {
            removeOfflineKeys(from: controller)
        }
    }
    private let sheetEscape = command("Close Find", UIKeyCommand.inputEscape, [], #selector(RemoteFilesAppDelegate.closeReaderFind(_:)))
    let sheetBack = command("Back", "[", .command, #selector(RemoteFilesAppDelegate.goBackInOfflineFiles(_:)))
    /// The reader shortcuts the sheet takes, each with the reader action it runs.
    let sheetReader: [(key: UIKeyCommand, action: (ReaderCommandActions) -> (() -> Void)?)] = [
        (command("Find", "f", .command, #selector(RemoteFilesAppDelegate.findInOfflineReader(_:))), \.find),
        (command("Find Next", "g", .command, #selector(RemoteFilesAppDelegate.findNextInOfflineReader(_:))), \.findNext),
        (command("Find Previous", "g", [.command, .shift], #selector(RemoteFilesAppDelegate.findPreviousInOfflineReader(_:))), \.findPrevious),
        (command("Show Source", "u", [.command, .alternate], #selector(RemoteFilesAppDelegate.toggleOfflineReaderSource(_:))), \.toggleSource),
        (command("Headings…", "j", [.command, .shift], #selector(RemoteFilesAppDelegate.showOfflineReaderHeadings(_:))), \.headings),
    ]
    private var offlineKeys: [UIKeyCommand] { [sheetEscape, sheetBack] + sheetReader.map(\.key) }
    private func removeOfflineKeys(from controller: UIViewController) {
        for key in offlineKeys { controller.removeKeyCommand(key) }
    }
    private func installOnOfflineFiles() {
        for (key, _) in sheetReader where key.input == "j" {
            key.title = offlineReader?.headingsTitle ?? "Headings…"
        }
        for (key, _) in sheetReader where key.input == "u" {
            key.title = offlineReader?.showsSource == true ? "Show Rendered" : "Show Source"
        }
        for session in offlineSessions.values {
            guard let controller = session.controller else { continue }
            for key in offlineKeys where controller.keyCommands?.contains(key) != true {
                controller.addKeyCommand(key)
            }
        }
    }
    /// A covering Headings/share sheet keeps its keys until it has been dismissed.
    private var offlineFilesInFront: Bool {
        guard let controller = activeOfflineSession?.controller else { return false }
        return controller.presentedViewController == nil
    }
    var frontmostOfflineReader: ReaderCommandActions? { offlineFilesInFront ? offlineReader : nil }
    var frontmostReader: ReaderCommandActions? { offlineFilesShows ? frontmostOfflineReader : SystemFindRouter.shared.reader }
    var frontmostOfflineBack: (() -> Void)? { offlineFilesInFront ? activeOfflineSession?.back : nil }
    // Each sheet owns its commands, including on Mac where several windows can remain key.
    private let presentations = NSHashTable<PresentationKeyHost.Controller>.weakObjects()
    func register(_ host: PresentationKeyHost.Controller) { presentations.add(host) }
    var frontmostPresentation: PresentationKeyHost.Controller? {
        guard let root else { return nil }
        return presentations.allObjects.first { $0.isInFront(of: root) }
    }
    /// Set while the scene's commands update.
    var folder: FolderCommandActions?
    func frontmostFolder(_ published: FolderCommandActions?, covered: Bool?) -> FolderCommandActions? {
        covered == true || offlineFilesShows ? nil : published
    }
    var allowsFileCommands: Bool { editingField == nil && editingTextView == nil && !userMovedFocus }
    // Recheck when the key arrives. Native alerts and popovers need not publish focused
    // values, and a menu may still be holding the command from before presentation.
    func canPerformFileCommand(_ command: FolderFileCommand) -> Bool {
        guard let root, root.presentedViewController == nil, !offlineFilesShows, allowsFileCommands else { return false }
        return folder?.fileCommands.contains(command) == true
    }
    func performFileCommand(_ command: FolderFileCommand) {
        guard canPerformFileCommand(command) else { return }
        folder?.performFileCommand?(command)
    }
    var closeFind: (() -> Void)?
    let escape = command("Close Find", UIKeyCommand.inputEscape, [], #selector(RemoteFilesAppDelegate.closeReaderFind(_:)))
    let next = command("Select Next", UIKeyCommand.inputDownArrow, [], #selector(RemoteFilesAppDelegate.selectNextFolderRow(_:)))
    let previous = command("Select Previous", UIKeyCommand.inputUpArrow, [], #selector(RemoteFilesAppDelegate.selectPreviousFolderRow(_:)))
    let open = command("Open Selection", "\r", [], #selector(RemoteFilesAppDelegate.openSelectedFolderRow(_:)))
    /// Tab and Shift-Tab, noticed and then declined, so they still move focus.
    let tabs = [UIKeyModifierFlags(), .shift].map { command(nil, "\t", $0, #selector(RemoteFilesAppDelegate.noticeTab(_:))) }
    private static func command(_ title: String?, _ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
        let command = title.map { UIKeyCommand(title: $0, action: action, input: input, modifierFlags: modifiers) }
            ?? UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)), name: UIWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(focusChanged(_:)), name: UIFocusSystem.didUpdateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(editingChanged(_:)), name: UITextField.textDidBeginEditingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(editingChanged(_:)), name: UITextField.textDidEndEditingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(editingChanged(_:)), name: UITextView.textDidBeginEditingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(editingChanged(_:)), name: UITextView.textDidEndEditingNotification, object: nil)
    }
    /// The text field being edited keeps the arrows and Return; a search field keeps Escape too,
    /// while Escape still closes Find from the Find field itself.
    private(set) weak var editingField: UITextField?
    private weak var editingTextView: UITextView?
    @objc private func editingChanged(_ notification: Notification) {
        objectWillChange.send()
        if let view = notification.object as? UITextView {
            if notification.name == UITextView.textDidBeginEditingNotification { editingTextView = view }
            else if editingTextView === view { editingTextView = nil }
            return
        }
        guard let field = notification.object as? UITextField else { return }
        if notification.name == UITextField.textDidBeginEditingNotification { editingField = field }
        else if editingField === field { editingField = nil }
    }
    @objc private func windowBecameKey(_ notification: Notification) {
        if let root = (notification.object as? UIWindow)?.rootViewController { attach(root) }
    }
    /// Installs the commands on the key window's root view controller once.
    func attach(_ root: UIViewController) {
        guard root !== self.root else { return }
        self.root = root
        installOnOfflineFiles()
        for command in tabs + [escape, next, previous, open] where root.keyCommands?.contains(command) != true {
            root.addKeyCommand(command)
        }
    }

    /// Closes Find in the reader in front: the root's, or Offline Files' while that sheet is in front.
    var frontmostCloseFind: (() -> Void)? {
        if let host = frontmostPresentation { return host.escape }
        if offlineFilesShows { return frontmostOfflineReader?.closeFind }
        guard let root, root.presentedViewController == nil else { return nil }
        return closeFind ?? (allowsFileCommands ? folder?.cancelSelection : nil)
    }

    /// Whether the key for `action` acts now, checked as it arrives.
    func canPerform(_ action: Selector) -> Bool {
        if action == escape.action || action == sheetEscape.action { return frontmostCloseFind != nil && !(editingField is UISearchTextField) }
        if action == sheetBack.action { return frontmostOfflineBack != nil }
        if let sheetKey = sheetReader.first(where: { $0.key.action == action }) {
            return frontmostOfflineReader.flatMap(sheetKey.action) != nil
        }
        guard let root, root.presentedViewController == nil else { return false }
        guard allowsFileCommands else { return false }
        if action == next.action || action == previous.action { return folder?.moveSelection != nil }
        if action == open.action { return folder?.openSelection != nil }
        return false
    }

    /// The user moved keyboard focus with Tab, into the library sidebar say, so the arrows and
    /// Return keep acting on it until focus leaves. Only Tab starts this: focus the system restores
    /// after an alert, or an arrow that reached the focus engine while a folder loaded, doesn't.
    private(set) var userMovedFocus = false {
        willSet { if newValue != userMovedFocus { objectWillChange.send() } }
    }
    private var lastTab = Date.distantPast
    func tabPressed() { lastTab = .now }
    @objc private func focusChanged(_ notification: Notification) {
        let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext
        focusMoved(to: context?.nextFocusedItem != nil)
    }
    func focusMoved(to item: Bool) {
        if !item { userMovedFocus = false }
        else if Date.now.timeIntervalSince(lastTab) < 1 { userMovedFocus = true }
    }
}

/// UIKit's Edit › Find items own ⌘F, ⌘G and ⇧⌘G, so UIKit drops SwiftUI commands that use those
/// keys. The items send `find:`, `findNext:` and `findPrevious:` up the responder chain, which
/// ends at the app delegate; SwiftUI's delegate passes them on to this adaptor. Install it with
/// `@UIApplicationDelegateAdaptor`. It also sets the app's UIKit appearance as the app launches.
public final class RemoteFilesAppDelegate: UIResponder, UIApplicationDelegate {
    public func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = PlainKeyCommands.shared // Watches for the window that becomes key.
        RemoteFilesStyle.installSearchFieldBackground()
        return true
    }
    @objc func performPresentationKey(_ command: UIKeyCommand) {
        PlainKeyCommands.shared.frontmostPresentation?.performKey(command)
    }
    @objc func closeReaderFind(_ sender: Any?) { PlainKeyCommands.shared.frontmostCloseFind?() }
    @objc func selectNextFolderRow(_ sender: Any?) { PlainKeyCommands.shared.folder?.moveSelection?(1) }
    @objc func selectPreviousFolderRow(_ sender: Any?) { PlainKeyCommands.shared.folder?.moveSelection?(-1) }
    @objc func openSelectedFolderRow(_ sender: Any?) { PlainKeyCommands.shared.folder?.openSelection?() }
    @objc func noticeTab(_ sender: Any?) {}
    @objc func goBackInOfflineFiles(_ sender: Any?) { PlainKeyCommands.shared.frontmostOfflineBack?() }
    @objc func findInOfflineReader(_ sender: Any?) { PlainKeyCommands.shared.frontmostOfflineReader?.find?() }
    @objc func findNextInOfflineReader(_ sender: Any?) { PlainKeyCommands.shared.frontmostOfflineReader?.findNext?() }
    @objc func findPreviousInOfflineReader(_ sender: Any?) { PlainKeyCommands.shared.frontmostOfflineReader?.findPrevious?() }
    @objc func toggleOfflineReaderSource(_ sender: Any?) { PlainKeyCommands.shared.frontmostOfflineReader?.toggleSource?() }
    @objc func showOfflineReaderHeadings(_ sender: Any?) { PlainKeyCommands.shared.frontmostOfflineReader?.headings?() }
    /// UIKit asks whether a key command's action has a target as its key arrives, and SwiftUI's
    /// delegate asks this adaptor. Answering no lets the key go on to the system: Tab moves focus,
    /// and an alert or menu over the window keeps Escape, Return and the arrows.
    override public func responds(to aSelector: Selector!) -> Bool {
        let keys = PlainKeyCommands.shared
        if aSelector == #selector(selectAll(_:)) { return keys.canPerformFileCommand(.selectAll) }
        if aSelector == #selector(performPresentationKey(_:)) { return keys.frontmostPresentation != nil }
        if aSelector == #selector(noticeTab(_:)) { keys.tabPressed(); return false }
        if ([keys.escape, keys.next, keys.previous, keys.open, keys.sheetBack] + keys.sheetReader.map(\.key)).contains(where: { $0.action == aSelector }) {
            return keys.canPerform(aSelector)
        }
        return super.responds(to: aSelector)
    }
    override public func selectAll(_ sender: Any?) { PlainKeyCommands.shared.performFileCommand(.selectAll) }
    override public func find(_ sender: Any?) { PlainKeyCommands.shared.frontmostReader?.find?() }
    override public func findNext(_ sender: Any?) { PlainKeyCommands.shared.frontmostReader?.findNext?() }
    override public func findPrevious(_ sender: Any?) { PlainKeyCommands.shared.frontmostReader?.findPrevious?() }
}

/// Focused state belongs to the window's view tree; retaining its window would form a cycle.
struct KeyboardWindowReference: Equatable {
    weak var window: UIWindow?
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.window === rhs.window }
}

/// Reports the scene's actual window to SwiftUI's focused values. UIWindow's key notification
/// alone does not track switches between iPad-app windows on Mac.
struct KeyboardWindowReader: UIViewRepresentable {
    var changed: (UIWindow?) -> Void
    func makeUIView(context: Context) -> WindowView { WindowView() }
    func updateUIView(_ view: WindowView, context: Context) { view.changed = changed }
    final class WindowView: UIView {
        var changed: ((UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            let window = window
            Task { @MainActor [weak self] in self?.changed?(window) }
        }
    }
}

/// Put plain keys on the presentation itself without taking first responder from its text field.
/// Return in Quick Open remains the field's ordinary submit action.
struct PresentationKeyHost: UIViewControllerRepresentable {
    struct Key {
        let title: String, input: String, modifiers: UIKeyModifierFlags, run: () -> Void
        let available: Bool
        let when: (() -> Bool)?
        init(_ title: String, _ input: String, _ modifiers: UIKeyModifierFlags = [], available: Bool = true,
             when: (() -> Bool)? = nil, run: @escaping () -> Void) {
            self.available = available
            self.when = when
            self.title = title; self.input = input; self.modifiers = modifiers; self.run = run
        }
    }
    let keys: [Key]
    let enabled: () -> Bool
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.enabled = enabled
        controller.update(keys)
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.detach() }

    final class Controller: UIViewController {
        weak var presentation: UIViewController?
        var enabled: () -> Bool = { false }
        private var actions: [Key] = []
        var escape: (() -> Void)? {
            actions.first { $0.input == UIKeyCommand.inputEscape && $0.available && ($0.when?() ?? true) }?.run
        }
        private var commands: [UIKeyCommand] = []
        override func loadView() { view = UIView(); view.isUserInteractionEnabled = false }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            var owner: UIViewController = self
            while let parent = owner.parent { owner = parent }
            guard presentation !== owner else { return }
            detach()
            presentation = owner
            PlainKeyCommands.shared.register(self)
            install()
        }
        func detach() {
            commands.forEach { presentation?.removeKeyCommand($0) }
            presentation = nil
        }
        func isInFront(of root: UIViewController) -> Bool {
            guard let presentation, presentation.viewIfLoaded?.window?.rootViewController === root,
                  !presentation.isBeingDismissed, presentation.presentedViewController == nil else { return false }
            return enabled()
        }
        func update(_ keys: [Key]) {
            let same = actions.elementsEqual(keys) { $0.input == $1.input && $0.modifiers == $1.modifiers && $0.available == $1.available }
            actions = keys
            if !same { install() }
        }
        private func install() {
            guard let presentation else { return }
            commands.forEach { presentation.removeKeyCommand($0) }
            commands = actions.filter(\.available).map { key in
                // Use the same selector as the window for Escape. UIKit can route it via either responder.
                let action = key.input == UIKeyCommand.inputEscape ? #selector(RemoteFilesAppDelegate.closeReaderFind(_:))
                    : #selector(RemoteFilesAppDelegate.performPresentationKey(_:))
                let command = UIKeyCommand(title: key.title, action: action,
                                           input: key.input, modifierFlags: key.modifiers)
                command.wantsPriorityOverSystemBehavior = true
                presentation.addKeyCommand(command)
                return command
            }
        }
        func performKey(_ key: UIKeyCommand) {
            guard enabled() else { return }
            actions.first { $0.available && ($0.when?() ?? true) && $0.input == key.input && $0.modifiers == key.modifierFlags }?.run()
        }
    }
}

extension EnvironmentValues {
    @Entry var offlineKeyboardScope: UUID?
}

/// Registers the presentation that actually contains Offline Files, not whichever controller
/// happened to become key last. Appearance runs after SwiftUI has attached the presentation.
struct OfflineKeyboardHost: UIViewControllerRepresentable {
    let scope: UUID
    func makeUIViewController(context: Context) -> Controller { Controller(scope: scope) }
    func updateUIViewController(_ controller: Controller, context: Context) {}
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        PlainKeyCommands.shared.removeOfflineFiles(controller.scope)
    }
    final class Controller: UIViewController {
        let scope: UUID
        init(scope: UUID) { self.scope = scope; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            var presentation: UIViewController = self
            while let parent = presentation.parent { presentation = parent }
            PlainKeyCommands.shared.attachOfflineFiles(presentation, in: scope)
        }
    }
}

#endif
