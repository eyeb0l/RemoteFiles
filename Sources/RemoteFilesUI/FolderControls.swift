#if os(iOS)
import SwiftUI

/// The folder column of a regular-width workspace can itself be only 260 points wide.
/// Fit labels to the actual space below the title, keeping the same actions at every size.
struct FolderControls<Connection: View, Upload: View>: View {
    let status: String
    let supportsUpload: Bool
    let select: (() -> Void)?
    let canSelect: Bool
    @ViewBuilder let connection: () -> Connection
    @ViewBuilder let upload: () -> Upload

    var body: some View {
        HStack(spacing: 8) {
            Menu(content: connection) {
                HStack(spacing: 5) {
                    let symbol = status == "Disconnected" ? "network.slash" : "network"
                    ViewThatFits(in: .horizontal) {
                        Label(status, systemImage: symbol).fixedSize()
                        Image(systemName: symbol)
                    }
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }
                .padding(.horizontal, 10).frame(minHeight: 32)
                .background(.quaternary, in: .capsule)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .layoutPriority(1)
            .menuIndicator(.hidden)
            .accessibilityLabel("Connection, \(status)")
            .accessibilityHint("Shows connection details and Disconnect")
            .accessibilityIdentifier("folder-connection")
            Spacer(minLength: 0)
            if supportsUpload {
                Menu(content: upload) { action("Upload", symbol: "square.and.arrow.up") }
                    .accessibilityLabel("Upload")
                    .accessibilityIdentifier("folder-upload")
            }
            if let select {
                Button(action: select) { action("Select", symbol: "checkmark.circle") }
                    .disabled(!canSelect)
                    .accessibilityLabel("Select")
                    .accessibilityIdentifier("folder-select")
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12)
    }

    private func action(_ title: String, symbol: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: symbol).fixedSize()
            Image(systemName: symbol)
        }
        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
}

enum FolderFreshness {
    case current, cached, refreshFailed

    var failure: String? {
        self == .refreshFailed ? "Showing cached listing — couldn’t refresh." : nil
    }
}

struct FolderListingAge: View {
    let loadedAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            Text("Updated \(loadedAt, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityLabel("Cached listing. Updated \(loadedAt, format: .relative(presentation: .numeric, unitsStyle: .wide))")
                .accessibilityIdentifier("folder-updated")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.bottom, 4)
    }
}
#endif
