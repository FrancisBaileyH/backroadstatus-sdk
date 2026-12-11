import SwiftUI
import BackroadStatusCore
import BackroadStatusMapKit

/// Drop-in list view that surfaces every unsent bulletin on disk — both
/// drafts the user is still composing and `.queued`/`.failed` submissions
/// that haven't landed on the server yet.
///
/// Rows are merged and sorted by recency. Tapping a draft resumes the
/// composer on that road; tapping a queued/failed row opens an action
/// dialog (Edit prefills the composer from the row's stored draft
/// snapshot, Retry re-attempts, Discard drops it).
///
/// The view takes the same `map:` builder as `BackroadStatusReportView` so
/// it can present the composer sheet using the host's map SDK of choice.
public struct BackroadStatusPendingBulletinsView<Map: View>: View {
    let mapStyleURL: URL
    let mapBuilder: (ComposerMapBinding) -> Map

    @ObservedObject private var queue = SubmissionQueue.shared
    @ObservedObject private var draftStore = DraftStore.shared

    @State private var actionSheetTarget: PendingSubmission?
    @State private var discardSubmissionTarget: PendingSubmission?
    @State private var discardDraftTarget: Draft?
    @State private var draftConflictTarget: PendingSubmission?
    @State private var missingSnapshotMessage: String?

    /// Non-nil presents the composer sheet. Set when the user taps a draft
    /// (direct resume) or completes an Edit flow (via takeForEdit).
    @State private var editingRoadId: EditingRoad?

    /// Held alongside `editingRoadId` while the composer sheet is open (Edit
    /// flow only) so the Revert button can hand the payload back to the
    /// queue for restoration. Nil when we opened the composer for a plain
    /// draft resume — there's nothing to revert there.
    @State private var editingSubmission: SubmissionForEdit?

    public init(
        mapStyleURL: URL,
        @ViewBuilder map mapBuilder: @escaping (ComposerMapBinding) -> Map
    ) {
        self.mapStyleURL = mapStyleURL
        self.mapBuilder = mapBuilder
    }

    public var body: some View {
        content
            .navigationTitle("Pending Bulletins")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog(
                "Pending bulletin",
                isPresented: Binding(
                    get: { actionSheetTarget != nil },
                    set: { if !$0 { actionSheetTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: actionSheetTarget
            ) { pending in
                Button("Edit") { handleEditTap(pending) }
                    .disabled(!pending.hasDraftSnapshot)
                if pending.state == .failed {
                    Button("Retry now") { retry(pending) }
                }
                Button("Discard", role: .destructive) { discardSubmissionTarget = pending }
                Button("Cancel", role: .cancel) {}
            } message: { pending in
                Text(pending.roadName ?? "Unnamed road")
            }
            .confirmationDialog(
                "Discard this bulletin?",
                isPresented: Binding(
                    get: { discardSubmissionTarget != nil },
                    set: { if !$0 { discardSubmissionTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: discardSubmissionTarget
            ) { pending in
                Button("Discard", role: .destructive) { discardSubmission(pending) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Your draft and any attached photos will be deleted.")
            }
            .confirmationDialog(
                "Discard this draft?",
                isPresented: Binding(
                    get: { discardDraftTarget != nil },
                    set: { if !$0 { discardDraftTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: discardDraftTarget
            ) { draft in
                Button("Discard", role: .destructive) { discardDraft(draft) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Your draft and any attached photos will be deleted.")
            }
            .confirmationDialog(
                "Replace draft for this road?",
                isPresented: Binding(
                    get: { draftConflictTarget != nil },
                    set: { if !$0 { draftConflictTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: draftConflictTarget
            ) { pending in
                Button("Replace draft", role: .destructive) { performEdit(pending) }
                Button("Cancel", role: .cancel) {}
            } message: { pending in
                Text("You already have a draft for \(pending.roadName ?? "this road"). Editing this bulletin will replace it.")
            }
            .alert(
                "Can't edit this entry",
                isPresented: Binding(
                    get: { missingSnapshotMessage != nil },
                    set: { if !$0 { missingSnapshotMessage = nil } }
                ),
                presenting: missingSnapshotMessage
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .sheet(item: $editingRoadId) { target in
                BackroadStatusReportView(
                    roadId: target.roadId,
                    mapStyleURL: mapStyleURL,
                    onRevert: editingSubmission == nil ? nil : revertCurrentEdit,
                    map: mapBuilder
                )
            }
            .onChange(of: editingRoadId) { newValue in
                // Sheet dismissed — drop the held restoration payload.
                // If the user tapped Revert, revertCurrentEdit already ran
                // before dismiss; after that we don't want this lingering
                // payload to be used again.
                if newValue == nil { editingSubmission = nil }
            }
    }

    private func revertCurrentEdit() {
        guard let submission = editingSubmission else { return }
        queue.restore(submission, photosFrom: DraftStore.photosDirectory())
        editingSubmission = nil
    }

    /// Union of drafts and queue entries, sorted newest-first by updatedAt
    /// (drafts) or createdAt (queue entries, which don't have a mutable
    /// "last touched" field).
    private var items: [PendingItem] {
        let draftRows = draftStore.drafts.map { PendingItem.draft($0) }
        let submissionRows = queue.pending.map { PendingItem.submission($0) }
        return (draftRows + submissionRows).sorted { $0.sortDate > $1.sortDate }
    }

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            emptyState
        } else {
            List {
                ForEach(items) { item in
                    row(for: item)
                        .contentShape(Rectangle())
                        .onTapGesture { handleTap(item) }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                handleSwipeDiscard(item)
                            } label: {
                                Label("Discard", systemImage: "trash")
                            }
                        }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("Nothing pending")
                .font(.headline)
            Text("Drafts you're working on, and submissions waiting to send, will show up here.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func row(for item: PendingItem) -> some View {
        switch item {
        case .draft(let draft):
            draftRow(for: draft)
        case .submission(let pending):
            submissionRow(for: pending)
        }
    }

    @ViewBuilder
    private func draftRow(for draft: Draft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(draft.roadName ?? "Unnamed road")
                .font(.headline)
                .lineLimit(1)
            Text("Saved \(PendingBulletinsFormatters.relative.localizedString(for: draft.updatedAt, relativeTo: Date()))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Label("Draft", systemImage: "square.and.pencil")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func submissionRow(for pending: PendingSubmission) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pending.roadName ?? "Unnamed road")
                .font(.headline)
                .lineLimit(1)
            Text("Saved \(PendingBulletinsFormatters.relative.localizedString(for: pending.createdAt, relativeTo: Date()))")
                .font(.caption)
                .foregroundStyle(.secondary)
            statusChip(for: pending)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func statusChip(for pending: PendingSubmission) -> some View {
        switch pending.state {
        case .queued:
            Label(queuedLabel(pending), systemImage: "arrow.up.circle.badge.clock")
                .font(.footnote)
                .foregroundStyle(.orange)
        case .failed:
            Label(failedLabel(pending), systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
                .lineLimit(3)
        }
    }

    private func queuedLabel(_ pending: PendingSubmission) -> String {
        if pending.pendingPhotoCount > 0 {
            return "Will submit when online (\(pending.pendingPhotoCount) photo\(pending.pendingPhotoCount == 1 ? "" : "s") pending)"
        }
        return "Will submit when online"
    }

    private func failedLabel(_ pending: PendingSubmission) -> String {
        if let err = pending.lastError, !err.isEmpty {
            return err
        }
        return "Submission failed."
    }

    // MARK: Actions

    private func handleTap(_ item: PendingItem) {
        switch item {
        case .draft(let draft):
            editingSubmission = nil
            editingRoadId = EditingRoad(roadId: draft.roadId)
        case .submission(let pending):
            actionSheetTarget = pending
        }
    }

    private func handleSwipeDiscard(_ item: PendingItem) {
        switch item {
        case .draft(let draft):
            discardDraftTarget = draft
        case .submission(let pending):
            discardSubmissionTarget = pending
        }
    }

    private func handleEditTap(_ pending: PendingSubmission) {
        guard pending.hasDraftSnapshot else {
            missingSnapshotMessage = "This submission was saved before Edit was available. Retry it as-is or discard and start a new report."
            return
        }
        // Drafts are per-road now, so the only collision is a same-road
        // draft the user is already authoring. Warn before clobbering it.
        if draftStore.draft(forRoadId: pending.pathId) != nil {
            draftConflictTarget = pending
            return
        }
        performEdit(pending)
    }

    private func performEdit(_ pending: PendingSubmission) {
        draftConflictTarget = nil
        guard let payload = queue.takeForEdit(
            id: pending.id,
            migratingPhotosTo: DraftStore.photosDirectory()
        ) else {
            missingSnapshotMessage = "This submission could no longer be found."
            return
        }
        guard let blob = payload.draftSnapshot,
              let draft = try? JSONDecoder.iso8601.decode(Draft.self, from: blob) else {
            // Draft couldn't be reconstructed — put the queue entry back
            // using the restoration payload so the user doesn't lose the
            // pending bulletin just because we can't open it for edit.
            queue.restore(payload, photosFrom: DraftStore.photosDirectory())
            missingSnapshotMessage = "This submission's draft couldn't be restored."
            return
        }
        // Clobber any same-road draft explicitly — the warn-replace prompt
        // above is the user's consent for this.
        if let existing = draftStore.draft(forRoadId: draft.roadId), existing.id != draft.id {
            draftStore.discard(id: existing.id)
        }
        draftStore.save(draft)
        editingSubmission = payload
        editingRoadId = EditingRoad(roadId: draft.roadId)
    }

    private func retry(_ pending: PendingSubmission) {
        Task { _ = try? await queue.retry(id: pending.id) }
    }

    private func discardSubmission(_ pending: PendingSubmission) {
        queue.cancel(id: pending.id)
    }

    private func discardDraft(_ draft: Draft) {
        draftStore.discard(id: draft.id)
        draftStore.pruneOrphanPhotos()
    }
}

/// Static state parked on a non-generic companion because Swift forbids
/// `static let` on generic types — same pattern as `Composer` next to
/// `ReportComposerView`.
private enum PendingBulletinsFormatters {
    static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()
}

/// Union of the two row kinds the pending view surfaces. Identifiable so
/// SwiftUI's ForEach can diff a single merged list across drafts and
/// queue entries without collisions.
private enum PendingItem: Identifiable {
    case draft(Draft)
    case submission(PendingSubmission)

    var id: String {
        switch self {
        case .draft(let d): return "draft:\(d.id.uuidString)"
        case .submission(let s): return "submission:\(s.id)"
        }
    }

    var sortDate: Date {
        switch self {
        case .draft(let d): return d.updatedAt
        case .submission(let s): return s.createdAt
        }
    }
}

/// Sheet-presentation payload. We don't reuse `PendingSubmission` because by
/// the time the sheet opens, the entry has already been popped off the
/// queue — this struct carries just the road identity the composer needs.
private struct EditingRoad: Identifiable, Equatable {
    let roadId: String
    var id: String { roadId }
}
