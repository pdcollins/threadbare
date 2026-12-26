import HNCore
import Observation
import SwiftUI

@MainActor
@Observable
final class FeedMultiSelectState {
    var editMode: EditMode = .inactive
    var selectedIDs: Set<Int> = []
    var hadNonEmptySelection = false
    var showDeleteConfirm = false
    var selectedDownloadedCount: Int = 0
    var selectedDownloadableCount: Int = 0
    var hasAnyUnreadSelected: Bool = false
    var hasAnyReadSelected: Bool = false

    @ObservationIgnored var onMarkRead: (() -> Void)?
    @ObservationIgnored var onMarkUnread: (() -> Void)?
    @ObservationIgnored var onDownloadSelected: (() -> Void)?
    @ObservationIgnored var onRequestDeleteLocal: (() -> Void)?

    var isActive: Bool { editMode == .active }
    var hasSelection: Bool { !selectedIDs.isEmpty }

    func finish() {
        selectedIDs.removeAll()
        hadNonEmptySelection = false
        showDeleteConfirm = false
        editMode = .inactive
    }

    func updateCapabilities(from stories: [Story]) {
        guard !selectedIDs.isEmpty else {
            selectedDownloadedCount = 0
            selectedDownloadableCount = 0
            hasAnyUnreadSelected = false
            hasAnyReadSelected = false
            return
        }
        let selected = stories.filter { selectedIDs.contains($0.id) }
        selectedDownloadedCount = selected.filter { $0.offlineStatus.isAvailableOffline }.count
        selectedDownloadableCount = selected.filter { !$0.offlineStatus.isAvailableOffline || $0.offlineStatus == .failed }.count
        hasAnyUnreadSelected = selected.contains { !$0.isRead }
        hasAnyReadSelected = selected.contains { $0.isRead }
    }
}

/// Docked Liquid Glass floating action capsule displayed over the bottom search area on iPhone Duo
/// when 2-finger multi-select is active.
struct FeedMultiSelectActionBar: View {
    @Bindable var multiSelect: FeedMultiSelectState

    var body: some View {
        HStack(spacing: 4) {
            Button { multiSelect.onMarkRead?() } label: {
                Image(systemName: "envelope.open")
                    .font(.system(size: 18, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(!multiSelect.hasAnyUnreadSelected)
            .accessibilityLabel("Mark Read")

            Button { multiSelect.onMarkUnread?() } label: {
                Image(systemName: "envelope.badge")
                    .font(.system(size: 18, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(!multiSelect.hasAnyReadSelected)
            .accessibilityLabel("Mark Unread")

            Button { multiSelect.onDownloadSelected?() } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(multiSelect.selectedDownloadableCount > 0 ? Color.orange : Color.secondary.opacity(0.45))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(multiSelect.selectedDownloadableCount == 0)
            .accessibilityLabel("Download Selected Posts")

            Button(role: .destructive) { multiSelect.onRequestDeleteLocal?() } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(multiSelect.selectedDownloadedCount > 0 ? Color.red : Color.secondary.opacity(0.45))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(multiSelect.selectedDownloadedCount == 0)
            .accessibilityLabel("Delete Local Copies")

            Divider()
                .frame(height: 22)
                .padding(.horizontal, 2)

            Button { multiSelect.finish() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("Done selecting")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.24), radius: 14, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qa.multiselect.duoBar")
    }
}
