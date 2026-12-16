#if os(iOS)
import PDFKit
import Synchronization
import SwiftUI
import RemoteFilesCore

/// Shared by the connected and saved readers. Only a readable, unlocked document publishes commands.
@MainActor @Observable final class PDFNavigationState {
    private(set) var document: PDFDocument?
    private(set) var ready = false
    private(set) var locked = false
    private(set) var restoration: SavedReadingPosition.Anchor?
    private(set) var outline: [OutlineEntry] = []
    var outlinePresented = false
    var page = 0
    private var appliedOpeningPage = false
    private var openingPage: Int?
    private weak var position: DocumentReadingPosition?
    @ObservationIgnored private weak var view: RestoringPDFView?

    func load(_ document: PDFDocument, openingPage: Int? = nil, position: DocumentReadingPosition?) {
        clear()
        self.document = document
        self.position = position
        self.openingPage = openingPage
        locked = document.isLocked
        if !locked { prepare(document) }
    }

    func unlock(password: inout String) -> Bool {
        let unlocked = document?.unlock(withPassword: password) == true
        password = ""
        if unlocked, let document { prepare(document) }
        return unlocked
    }

    private func prepare(_ document: PDFDocument) {
        locked = false
        guard document.pageCount > 0 else { return }
        restoration = RemoteMediaView.pdfRestoration(openingPage: appliedOpeningPage ? nil : openingPage,
                                                     saved: position?.pdfAnchor, pageCount: document.pageCount)
        appliedOpeningPage = true
        if let restoration { position?.pdfAnchor = restoration }
        page = restoration?.ordinal ?? 0
        outline = Self.entries(in: document)
        ready = true
    }

    func clear() {
        closeFind()
        outlinePresented = false
        outline = []
        view = nil
        document = nil
        position = nil
        restoration = nil
        ready = false
        locked = false
    }

    func attach(_ view: RestoringPDFView) {
        guard view.document === document else { return }
        self.view = view
    }

    func detach(_ view: RestoringPDFView) {
        guard self.view === view else { return }
        self.view = nil
        // Stop callbacks synchronously during dismantleUIView without mutating @Observable state mid-update.
        stopSearchWork()
        Task { @MainActor [weak self] in
            guard let self, self.view == nil else { return }
            self.closeFind()
        }
    }

    struct OutlineEntry: Identifiable {
        let id: Int
        let title: String
        let level: Int
        let pageNumber: Int?
        let destination: PDFDestination
    }

    private static func entries(in document: PDFDocument) -> [OutlineEntry] {
        guard let root = document.outlineRoot else { return [] }
        var result: [OutlineEntry] = []
        // Bound all visits, including missing destinations and malformed trees.
        var remaining = 500
        func visit(_ parent: PDFOutline, level: Int) {
            guard level < 6 else { return }
            for index in 0..<parent.numberOfChildren {
                guard remaining > 0 else { return }
                remaining -= 1
                guard let item = parent.child(at: index) else { continue }
                if let destination = item.destination ?? (item.action as? PDFActionGoTo)?.destination,
                   let page = destination.page, page.document === document {
                    let ordinal = document.index(for: page)
                    let title = item.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    result.append(.init(id: result.count, title: title.isEmpty ? "Untitled" : title, level: level,
                                        pageNumber: ordinal == NSNotFound ? nil : ordinal + 1, destination: destination))
                }
                visit(item, level: level + 1)
            }
        }
        visit(root, level: 0)
        return result
    }

    func jump(to index: Int) {
        guard ready, let document, (0..<document.pageCount).contains(index),
              let target = document.page(at: index), let view else { return }
        view.go(to: target)
        page = index
        position?.pdfAnchor = .init(kind: "pdf-page", ordinal: index)
    }

    func jump(to entry: OutlineEntry) {
        guard let view, entry.destination.page?.document === document else { return }
        view.go(to: entry.destination)
        if let number = entry.pageNumber { page = number - 1 }
        position?.capturePDFPosition?()
        outlinePresented = false
    }

    private(set) var isFinding = false
    private(set) var focusRequest = 0
    var restoreRequest = 0
    var query = "" {
        didSet { if query != oldValue { search() } }
    }
    private(set) var matches: [PDFSelection] = []
    private(set) var selected = 0
    private(set) var truncated = false
    private(set) var searching = false
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var delegate: FindDelegate?

    var status: String {
        if query.isEmpty { return " " }
        if searching { return "Searching…" }
        if matches.isEmpty { return "No results" }
        return "\(selected + 1) of \(matches.count)\(truncated ? "+" : "")"
    }

    func startFind() {
        guard ready else { return }
        isFinding = true
        focusRequest += 1
    }

    func closeFind() {
        isFinding = false
        query = ""
    }

    private func stopSearchWork() {
        debounce?.cancel()
        debounce = nil
        if let delegate, document?.delegate === delegate {
            document?.delegate = nil
            if document?.isFinding == true { document?.cancelFindString() }
        }
        delegate = nil
    }

    private func cancelSearch() {
        stopSearchWork()
        searching = false
    }

    private func search() {
        cancelSearch()
        matches = []
        selected = 0
        truncated = false
        view?.highlightedSelections = nil
        view?.clearSelection()
        guard isFinding, !query.isEmpty else { return }
        searching = true
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, let document, ready else { return }
            let delegate = FindDelegate(self)
            self.delegate = delegate
            document.delegate = delegate
            document.beginFindString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
        }
    }

    /// A fresh delegate per query keeps late deliveries from a cancelled search out of its successor.
    @MainActor private final class FindDelegate: NSObject, PDFDocumentDelegate {
        private static nonisolated let limit = 500
        private nonisolated let pending = Mutex((count: 0, overflow: false, matches: [PDFSelection]()))
        weak var owner: PDFNavigationState?
        init(_ owner: PDFNavigationState) { self.owner = owner }

        nonisolated func didMatchString(_ instance: PDFSelection) {
            // PDFKit may deliver many matches before the main queue can drain them.
            // Bound pending results too, and publish each burst as one UI update.
            // Allow one extra hit past `limit` so an exact 500-match document isn't labelled "500+".
            let schedule = pending.withLock { batch -> Bool in
                guard !batch.overflow else { return false }
                if batch.count == Self.limit {
                    batch.overflow = true
                    return batch.matches.isEmpty
                }
                batch.count += 1
                batch.matches.append(instance)
                return batch.matches.count == 1
            }
            if schedule { DispatchQueue.main.async { [weak self] in self?.publish() } }
        }

        private func publish() {
            guard let owner, owner.delegate === self else { return }
            let (newMatches, overflow) = pending.withLock { batch -> ([PDFSelection], Bool) in
                defer { batch.matches = [] }
                return (batch.matches, batch.overflow)
            }
            let first = owner.matches.isEmpty
            owner.matches.append(contentsOf: newMatches)
            if first, !owner.matches.isEmpty { owner.move(0) }
            if overflow {
                owner.truncated = true
                owner.cancelSearch()
            }
        }

        nonisolated func documentDidEndDocumentFind(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let owner, owner.delegate === self else { return }
                owner.cancelSearch()
            }
        }
    }

    func move(_ delta: Int) {
        guard !matches.isEmpty else { return }
        selected = (selected + delta + matches.count) % matches.count
        let match = matches[selected]
        view?.highlightedSelections = [match]
        view?.setCurrentSelection(match, animate: true)
        view?.go(to: match)
    }

    func configure(_ actions: inout ReaderCommandActions) {
        guard ready, !outlinePresented else { return }
        actions.find = startFind
        if isFinding {
            actions.closeFind = closeFind
            if !matches.isEmpty {
                actions.findNext = { self.move(1) }
                actions.findPrevious = { self.move(-1) }
            }
        }
        if !outline.isEmpty {
            actions.headingsTitle = "Outline…"
            actions.headings = { self.outlinePresented = true }
        }
    }

    var bottomBar: ReaderBottomBar {
        ReaderBottomBar(findTitle: "Find in PDF", find: startFind,
                        headings: outline.isEmpty ? nil : { self.outlinePresented = true }, headingsTitle: "Outline")
    }

    @ViewBuilder var menu: some View {
        Button("Find in PDF", systemImage: "magnifyingglass", action: startFind)
        if !outline.isEmpty {
            Button("Outline", systemImage: "list.bullet.indent") { self.outlinePresented = true }
        }
    }
}

struct PDFReaderView: View {
    @Bindable var navigation: PDFNavigationState
    let filename: String
    let readingPosition: DocumentReadingPosition?
    let foreground: Bool
    let confirmExternalLink: (URL) -> Void

    var body: some View {
        if let document = navigation.document {
            if navigation.ready {
                PDFDocumentView(document: document, restoration: navigation.restoration, readingPosition: readingPosition,
                                onPageChange: { navigation.page = $0 }, confirmExternalLink: confirmExternalLink,
                                navigation: navigation)
                    .accessibilityLabel("PDF \(filename), \(document.pageCount) \(document.pageCount == 1 ? "page" : "pages")")
                    .overlay(alignment: .bottomLeading) {
                        PDFPageBadge(page: min(navigation.page + 1, document.pageCount), count: document.pageCount,
                                     onJump: navigation.jump(to:))
                    }
                    .safeAreaBar(edge: .top, spacing: 0) {
                        if navigation.isFinding {
                            ReaderFindControls(query: $navigation.query, status: navigation.status,
                                               hasMatches: !navigation.matches.isEmpty, isCovered: navigation.outlinePresented,
                                               focusRequest: navigation.focusRequest, restoreRequest: navigation.restoreRequest,
                                               move: navigation.move, close: navigation.closeFind)
                        }
                    }
                    .sheet(isPresented: $navigation.outlinePresented, onDismiss: {
                        if navigation.isFinding { navigation.restoreRequest += 1 }
                    }) {
                        PDFOutlineView(navigation: navigation).coversKeyboardCommands()
                    }
            } else if navigation.locked {
                PDFUnlockView(navigation: navigation, filename: filename, foreground: foreground)
                    .id(ObjectIdentifier(document))
            } else {
                ContentUnavailableView("Couldn’t open PDF", systemImage: "exclamationmark.doc",
                                       description: Text(MediaPreviewError.invalidPDF.localizedDescription))
            }
        }
    }
}

private struct PDFUnlockView: View {
    let navigation: PDFNavigationState
    let filename: String
    let foreground: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var incorrect = false

    var body: some View {
        ContentUnavailableView {
            Label(RemotePath.displayName(filename), systemImage: "lock")
        } description: {
            Text("This PDF is password protected.")
        } actions: {
            VStack(spacing: 12) {
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder).onSubmit(unlock)
                if incorrect { Text("Incorrect password. Try again.").foregroundStyle(.red).font(.footnote) }
                Button("Unlock", action: unlock).buttonStyle(.borderedProminent).disabled(password.isEmpty)
            }.frame(maxWidth: 320)
        }
        .onDisappear { password = "" }
        .onChange(of: password) { _, value in if !value.isEmpty { incorrect = false } }
        .onChange(of: foreground) { _, active in if !active { password = "" } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { password = "" } }
    }

    private func unlock() {
        guard !password.isEmpty else { return }
        incorrect = !navigation.unlock(password: &password)
        if incorrect { UIAccessibility.post(notification: .announcement, argument: "Incorrect password. Try again.") }
    }
}

private struct PDFOutlineView: View {
    let navigation: PDFNavigationState
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List(navigation.outline) { entry in
                Button { navigation.jump(to: entry) } label: {
                    HStack {
                        Text(entry.title).multilineTextAlignment(.leading)
                            .padding(.leading, CGFloat(entry.level) * 14)
                        Spacer()
                        if let page = entry.pageNumber {
                            Text("\(page)").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }.foregroundStyle(.primary)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Outline").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
#endif
