#if os(iOS)
import SwiftUI
import RemoteFilesCore

extension RemoteFolderSearch.ContentMatch {
    func destination(query: String, options: SearchQueryOptions, savedRoot: String?) -> RemoteEntry {
        let file = savedRoot.map { root in
            RemoteEntry(name: entry.name, path: entry.path, kind: .file, size: entry.size,
                        modifiedAt: entry.modifiedAt, canonicalRoot: root)
        } ?? entry
        if let page { return file.openingPage(page) }
        return file.openingPassage(passage(query: query, options: options))
    }
}

struct SearchOptionsControls: View {
    @Binding var options: SearchQueryOptions
    var body: some View {
        Toggle("Match Case", isOn: $options.caseSensitive)
        Toggle("Whole Words", isOn: $options.wholeWord)
        Picker("File Type", selection: $options.fileExtension) {
            Text("All Supported Types").tag("")
            Text("Markdown (.md)").tag("md")
            Text("Text (.txt)").tag("txt")
            Text("PDF (.pdf)").tag("pdf")
            Text("PNG (.png)").tag("png")
            Text("JPEG (.jpg)").tag("jpg")
            if !["", "md", "txt", "pdf", "png", "jpg"].contains(options.fileExtension) {
                Text(options.fileExtension).tag(options.fileExtension)
            }
        }
    }
}

extension SearchIndexSnapshot {
    var partialExplanation: String {
        guard let summary = partialSummary else { return "Some files were skipped or a limit was reached." }
        var reasons: [String] = []
        switch summary.stop {
        case .timeLimit: reasons.append("The build ran out of time. Update the index to continue.")
        case .byteLimit: reasons.append("The build reached its byte limit. Update the index or build from a smaller folder.")
        case .folderLimit: reasons.append("The build reached its folder limit. Build from a subfolder.")
        case .fileLimit: reasons.append("The build reached its file limit. Build from a smaller folder.")
        case .matchLimit, .serverLimit: reasons.append("The search stopped early. Build from a smaller folder.")
        case nil: break
        }
        func count(_ number: Int, _ singular: String, _ plural: String) {
            if number > 0 { reasons.append("\(number.formatted()) \(number == 1 ? singular : plural).") }
        }
        count(summary.skippedFiles, "file skipped", "files skipped")
        count(summary.unreadableFiles, "file couldn’t be read", "files couldn’t be read")
        count(summary.truncatedFiles, "file only partly indexed", "files only partly indexed")
        count(summary.unreadableFolders, "folder couldn’t be read", "folders couldn’t be read")
        count(summary.skippedDeepFolders, "folder beyond the depth limit", "folders beyond the depth limit")
        return reasons.isEmpty ? "Some files were skipped or a limit was reached." : reasons.joined(separator: " ")
    }
}

/// Builds, updates and deletes a folder's saved index. The folder's own Contents search reads it, as Saved.
struct SearchIndexView: View {
    let model: AppModel
    let profile: ConnectionProfile
    let root: String
    let includeHidden: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: SearchIndexSnapshot?
    @State private var extraction = SearchExtractionOptions(includePDF: true)
    @State private var error: String?
    @State private var building = false
    /// Update keeps unchanged files; Rebuild reads every file again.
    @State private var rereadsEverything = false
    @State private var adoptedSavedOptions = false
    @State private var buildSummary: String?
    @State private var buildRevision = 0
    @State private var buildSession = 0
    @State private var progress = RemoteFolderSearch.Update()
    @State private var updatesAutomatically = false
    @State private var optionsExpanded = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(root).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if let snapshot {
                        Text("Saved \(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(snapshot.documents.count) files")
                            .accessibilityIdentifier("saved-search-index-date")
                        Text("To search it, search this folder, then choose Contents and Saved.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if snapshot.isPartial {
                            Text(snapshot.partialExplanation).font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Build an index to search the text in this folder’s files without reading them all again.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if building {
                        ProgressView("Indexing… \(progress.filesSearched) files checked" +
                                     (progress.reusedFiles > 0 ? ", \(progress.reusedFiles) unchanged" : ""))
                        Button("Cancel Build", role: .cancel) { building = false; buildRevision += 1 }
                    } else if let automatic = model.indexUpdates.progress[updateKey] {
                        ProgressView("Updating automatically… \(automatic.filesSearched) files checked" +
                                     (automatic.reusedFiles > 0 ? ", \(automatic.reusedFiles) unchanged" : ""))
                            .accessibilityIdentifier("saved-search-index-automatic-progress")
                        Button("Stop Update", role: .cancel) { model.indexUpdates.cancel(profile, root: root) }
                    }
                    if !building {
                        if snapshot != nil {
                            Button("Update Index") { startBuild(rereadingEverything: false) }
                                .disabled(!model.isForeground || model.isDisconnecting)
                        }
                        Button(snapshot == nil ? "Build Index" : "Rebuild Index") { startBuild(rereadingEverything: true) }
                            .disabled(!model.isForeground || model.isDisconnecting)
                        if let buildSummary {
                            Text(buildSummary).font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("saved-search-index-summary")
                        } else if let outcome = model.indexUpdates.outcome(profile, root: root) {
                            Text(outcome.message).font(.caption).foregroundStyle(outcome.failed ? .red : .secondary)
                                .accessibilityIdentifier("saved-search-index-automatic-summary")
                        }
                        if snapshot != nil || error != nil {
                            Button("Delete Index", role: .destructive) { Task { await removeIndex() } }
                        }
                    }
                }
                if snapshot != nil {
                    Section {
                        Toggle("Update Automatically", isOn: automaticBinding).disabled(building)
                    } footer: {
                        Text("Updates while the app is open, when you visit this folder and the index is over \(Self.automaticMinutes) minutes old.")
                    }
                }
                Section {
                    DisclosureGroup("Options", isExpanded: $optionsExpanded) {
                        Toggle("Include PDF Text", isOn: $extraction.includePDF)
                        Toggle("Recognize Text in Images and Scans", isOn: $extraction.includeOCR)
                    }
                } footer: {
                    if optionsExpanded {
                        Text("PDF and image choices take effect the next time you build or update.")
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .accessibilityIdentifier("saved-search-index-list")
            .navigationTitle("Saved Search Index")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onChange(of: model.sessionRevision) { _, _ in
                building = false; snapshot = nil; dismiss()
            }
            .task(id: model.isForeground) { await observeIndex() }
            .task(id: "\(buildRevision)-\(model.isForeground)-\(model.sessionRevision)") { await buildIndex() }
        }
    }

    private static let automaticMinutes = Int(SearchIndexSnapshot.automaticUpdateInterval / 60)
    private var updateKey: String { AutomaticSearchIndexUpdater.key(profile, root: root) }

    private var automaticBinding: Binding<Bool> {
        Binding(get: { updatesAutomatically }, set: { enabled in
            updatesAutomatically = enabled
            if !enabled { model.indexUpdates.cancel(profile, root: root) }
            Task { await setUpdatesAutomatically(enabled) }
        })
    }

    private func setUpdatesAutomatically(_ enabled: Bool) async {
        do {
            try await model.searchIndexStore().setUpdatesAutomatically(enabled, profile: profile, root: root)
            // Turning it on updates an index that is already old enough straight away.
            if enabled { await model.indexUpdates.updateIfDue(profile, root: root, model: model) }
        } catch {
            updatesAutomatically = !enabled
            self.error = error.localizedDescription
        }
    }

    private func startBuild(rereadingEverything: Bool) {
        model.indexUpdates.cancel(profile, root: root); model.indexUpdates.clearOutcome(profile, root: root)
        rereadsEverything = rereadingEverything
        buildSession = model.sessionRevision; building = true; buildRevision += 1
    }

    private func observeIndex() async {
        guard model.isForeground else { snapshot = nil; return }
        let store = await model.searchIndexStore()
        do {
            for await _ in try await store.changes(profile: profile, root: root) {
                guard !Task.isCancelled, model.isForeground else { return }
                snapshot = nil
                await loadIndex(store)
            }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func loadIndex(_ store: SearchIndexStore) async {
        do {
            let saved = try await store.load(profile: profile, root: root)
            try Task.checkCancellation()
            let automatic = saved == nil ? false : try await store.updatesAutomatically(profile: profile, root: root)
            try Task.checkCancellation()
            snapshot = saved; updatesAutomatically = automatic
            // Start from the saved index's choices so Update can keep its unchanged files.
            if let saved, !adoptedSavedOptions, !building { extraction = saved.extraction }
            adoptedSavedOptions = true
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func buildIndex() async {
        guard building else { return }
        guard model.isForeground, !model.isDisconnecting, buildSession == model.sessionRevision else { building = false; return }
        let revision = model.sessionRevision, build = buildRevision
        error = nil; buildSummary = nil; progress = .init()
        let previous = rereadsEverything ? nil : self.snapshot
        var final = RemoteFolderSearch.Update()
        let store = await model.searchIndexStore()
        var reservation: UUID?
        // A build that saves nothing gives up its reservation, which holds automatic updates off.
        // Not awaited: the sheet's task is cancelled when it closes, and this must still run.
        defer { if let reservation { Task { await store.endBuild(profile: profile, root: root, generation: reservation) } } }
        let shown = newestProgress { (update: RemoteFolderSearch.Update) in
            guard building, buildRevision == build, model.sessionRevision == revision else { return }
            progress = update
        }
        defer { shown.finish() }
        do {
            let generation = try await store.beginBuild(profile: profile, root: root)
            reservation = generation
            let snapshot = try await RemoteFolderSearch.buildIndex(below: root, profile: profile,
                service: model.searchService, includeHidden: includeHidden, extraction: extraction, reusing: previous) { update in
                final = update
                shown.yield(update)
            }
            try Task.checkCancellation()
            guard model.sessionRevision == revision, model.isForeground else { return }
            try await store.save(snapshot, profile: profile, root: root, generation: generation)
            reservation = nil
            try Task.checkCancellation()
            // The shared store publishes the committed snapshot to every window.
            let read = final.filesSearched - final.reusedFiles
            buildSummary = previous == nil ? nil
                : "Read \(read) new or changed \(read == 1 ? "file" : "files") and kept \(final.reusedFiles) unchanged."
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
                if model.isSecurityError(error) { dismiss(); model.handle(error, profile: profile) }
            }
        }
        if !Task.isCancelled { building = false }
    }

    private func removeIndex() async {
        do {
            model.indexUpdates.cancel(profile, root: root); model.indexUpdates.clearOutcome(profile, root: root)
            try await model.searchIndexStore().remove(profile: profile, root: root)
            updatesAutomatically = false; snapshot = nil; error = nil; buildSummary = nil
        } catch { self.error = error.localizedDescription }
    }
}
#endif
