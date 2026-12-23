package com.backroadstatus.sdk.composer

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Inbox
import androidx.compose.material.icons.filled.MoveToInbox
import androidx.compose.material.icons.filled.ReportProblem
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.backroadstatus.sdk.core.PendingSubmission
import com.backroadstatus.sdk.core.SubmissionQueue
import com.backroadstatus.sdk.core.SubmissionState
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch

/**
 * Drop-in list that surfaces every unsent bulletin on disk — both drafts
 * the user is still composing and queued/failed submissions that haven't
 * landed on the server.
 *
 * Tapping a draft resumes the composer on that road. Tapping a queued or
 * failed submission opens an action dialog (Edit, Retry, Discard). Drafts
 * and submissions are merged into a single list sorted newest-first.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BackroadStatusPendingBulletinsScreen(
    mapStyleUrl: String,
    onDismiss: () -> Unit,
    mapBuilder: @Composable (ComposerMapBinding) -> Unit,
) {
    BackroadStatusPendingBulletinsScreen(mapStyleUrl, onDismiss, onOpenReport = null, mapBuilder = mapBuilder)
}

/** Allows the host to present resumed reports in its own navigation destination. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BackroadStatusPendingBulletinsScreen(
    mapStyleUrl: String,
    onDismiss: () -> Unit,
    onOpenReport: ((String) -> Unit)?,
    mapBuilder: @Composable (ComposerMapBinding) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    val queueState = remember { mutableStateOf<SubmissionQueue?>(null) }
    val draftStoreState = remember { mutableStateOf<DraftStore?>(null) }
    LaunchedEffect(Unit) {
        queueState.value = SubmissionQueue.shared(context)
        draftStoreState.value = DraftStore.shared(context)
    }
    val queue = queueState.value
    val draftStore = draftStoreState.value
    val pending by (queue?.pending ?: MutableStateFlow(emptyList())).collectAsState()
    val drafts by (draftStore?.drafts ?: MutableStateFlow(emptyList())).collectAsState()

    val items: List<PendingItem> = remember(pending, drafts) {
        val merged = drafts.map { PendingItem.DraftItem(it) } +
            pending.map { PendingItem.SubmissionItem(it) }
        merged.sortedByDescending { it.sortKey }
    }

    var actionSheetTarget by remember { mutableStateOf<PendingSubmission?>(null) }
    var discardSubmissionTarget by remember { mutableStateOf<PendingSubmission?>(null) }
    var discardDraftTarget by remember { mutableStateOf<Draft?>(null) }
    var draftConflictTarget by remember { mutableStateOf<PendingSubmission?>(null) }
    var missingSnapshotMessage by remember { mutableStateOf<String?>(null) }
    var editingDraft by remember { mutableStateOf<String?>(null) } // roadId
    val openReport: (String) -> Unit = onOpenReport ?: { roadId -> editingDraft = roadId }

    // No self-owned toolbar — the host supplies its own navigation chrome
    // (parity with iOS, which just sets `.navigationTitle` on the parent
    // NavigationStack). `onDismiss` is still exposed for callers that want
    // a Close affordance from inside a composer flow (Edit/Revert), but the
    // tab-embedded host doesn't wire one up.
    if (items.isEmpty()) {
        Box(
            modifier = Modifier.fillMaxSize().padding(horizontal = 32.dp),
            contentAlignment = Alignment.Center,
        ) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Icon(Icons.Filled.Inbox, contentDescription = null, modifier = Modifier.size(56.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Text("Nothing pending", style = MaterialTheme.typography.titleMedium)
                Text(
                    "Drafts you're working on, and submissions waiting to send, will show up here.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                )
            }
        }
    } else {
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(vertical = 8.dp),
        ) {
            items(items, key = { it.rowKey }) { item ->
                when (item) {
                    is PendingItem.DraftItem -> DraftRow(
                        draft = item.draft,
                        onTap = { openReport(item.draft.roadId) },
                        onDiscard = { discardDraftTarget = item.draft },
                    )
                    is PendingItem.SubmissionItem -> SubmissionRow(
                        submission = item.submission,
                        onTap = { actionSheetTarget = item.submission },
                    )
                }
                HorizontalDivider()
            }
        }
    }

    // Submission action dialog.
    actionSheetTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { actionSheetTarget = null },
            title = { Text(target.roadName ?: "Unnamed road") },
            text = { Text(if (target.state == SubmissionState.failed) "Submission failed." else "Will submit when online.") },
            confirmButton = {
                Column {
                    TextButton(
                        enabled = target.hasDraftSnapshot,
                        onClick = {
                            actionSheetTarget = null
                            // Per-road drafts, so the only collision is a same-road
                            // draft the user is already authoring. Warn before clobbering.
                            if (draftStore?.draft(forRoadId = target.pathId) != null) {
                                draftConflictTarget = target
                            } else {
                                val ok = performEdit(target, queue, draftStore) { roadId ->
                                    openReport(roadId)
                                }
                                if (ok == null) missingSnapshotMessage = "This submission could no longer be found."
                            }
                        },
                    ) { Text("Edit") }
                    if (target.state == SubmissionState.failed) {
                        TextButton(onClick = {
                            actionSheetTarget = null
                            scope.launch { runCatching { queue?.retry(target.id) } }
                        }) { Text("Retry now") }
                    }
                    TextButton(onClick = { actionSheetTarget = null; discardSubmissionTarget = target }) {
                        Text("Discard", color = MaterialTheme.colorScheme.error)
                    }
                    TextButton(onClick = { actionSheetTarget = null }) { Text("Cancel") }
                }
            },
        )
    }

    discardSubmissionTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { discardSubmissionTarget = null },
            title = { Text("Discard this bulletin?") },
            text = { Text("Your draft and any attached photos will be deleted.") },
            confirmButton = {
                TextButton(onClick = {
                    queue?.cancel(target.id)
                    discardSubmissionTarget = null
                }) { Text("Discard", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = {
                TextButton(onClick = { discardSubmissionTarget = null }) { Text("Cancel") }
            },
        )
    }

    discardDraftTarget?.let { draft ->
        AlertDialog(
            onDismissRequest = { discardDraftTarget = null },
            title = { Text("Discard this draft?") },
            text = { Text("Your draft and any attached photos will be deleted.") },
            confirmButton = {
                TextButton(onClick = {
                    draftStore?.discard(id = draft.id)
                    draftStore?.pruneOrphanPhotos()
                    discardDraftTarget = null
                }) { Text("Discard", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = {
                TextButton(onClick = { discardDraftTarget = null }) { Text("Cancel") }
            },
        )
    }

    draftConflictTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { draftConflictTarget = null },
            title = { Text("Replace draft for this road?") },
            text = {
                val name = target.roadName ?: "this road"
                Text("You already have a draft for $name. Editing this bulletin will replace it.")
            },
            confirmButton = {
                TextButton(onClick = {
                    draftConflictTarget = null
                    // Explicit consent to clobber — drop the same-road draft first.
                    draftStore?.draft(forRoadId = target.pathId)?.let { draftStore.discard(id = it.id) }
                    val ok = performEdit(target, queue, draftStore) { roadId ->
                        openReport(roadId)
                    }
                    if (ok == null) missingSnapshotMessage = "This submission could no longer be found."
                }) { Text("Replace draft", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = {
                TextButton(onClick = { draftConflictTarget = null }) { Text("Cancel") }
            },
        )
    }

    missingSnapshotMessage?.let { msg ->
        AlertDialog(
            onDismissRequest = { missingSnapshotMessage = null },
            title = { Text("Can't edit this entry") },
            text = { Text(msg) },
            confirmButton = { TextButton(onClick = { missingSnapshotMessage = null }) { Text("OK") } },
        )
    }

    editingDraft?.let { roadId ->
        val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        ModalBottomSheet(onDismissRequest = { editingDraft = null }, sheetState = sheetState) {
            BackroadStatusReportScreen(
                roadId = roadId,
                mapStyleUrl = mapStyleUrl,
                // onRevert left null — a non-null lambda flips the composer
                // into iOS's silent-revert Cancel path, but Android's Revert
                // isn't wired yet. Nil here falls through to the regular
                // "Save for later / Discard / Keep editing" cancel dialog so
                // tapping Cancel on an edit-of-pending doesn't silently
                // delete the user's work.
                onRevert = null,
                onDismiss = { editingDraft = null },
                mapBuilder = mapBuilder,
            )
        }
    }
}

/** Union row kind the pending view surfaces. */
private sealed class PendingItem {
    abstract val rowKey: String
    abstract val sortKey: Long

    data class DraftItem(val draft: Draft) : PendingItem() {
        override val rowKey: String get() = "draft:${draft.id}"
        override val sortKey: Long get() = draft.updatedAt
    }

    data class SubmissionItem(val submission: PendingSubmission) : PendingItem() {
        override val rowKey: String get() = "submission:${submission.id}"
        override val sortKey: Long get() = submission.createdAt
    }
}

@Composable
private fun DraftRow(draft: Draft, onTap: () -> Unit, onDiscard: () -> Unit) {
    val relative = remember(draft.updatedAt) {
        android.text.format.DateUtils.getRelativeTimeSpanString(draft.updatedAt).toString()
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 10.dp),
    ) {
        Text(draft.roadName ?: "Unnamed road", style = MaterialTheme.typography.titleSmall)
        Text("Saved $relative", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.size(4.dp))
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.Edit, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(16.dp))
            Spacer(Modifier.size(6.dp))
            Text("Draft", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Spacer(Modifier.size(4.dp))
        Row {
            TextButton(onClick = onTap) { Text("Resume") }
            TextButton(onClick = onDiscard) { Text("Discard", color = MaterialTheme.colorScheme.error) }
        }
    }
}

@Composable
private fun SubmissionRow(submission: PendingSubmission, onTap: () -> Unit) {
    val relative = remember(submission.createdAt) {
        android.text.format.DateUtils.getRelativeTimeSpanString(submission.createdAt).toString()
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 10.dp),
    ) {
        Text(submission.roadName ?: "Unnamed road", style = MaterialTheme.typography.titleSmall)
        Text("Saved $relative", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.size(4.dp))
        when (submission.state) {
            SubmissionState.queued -> Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.MoveToInbox, contentDescription = null, tint = Color(0xFFEF6C00), modifier = Modifier.size(16.dp))
                Spacer(Modifier.size(6.dp))
                val base = if (submission.pendingPhotoCount > 0)
                    "Will submit when online (${submission.pendingPhotoCount} photo${if (submission.pendingPhotoCount == 1) "" else "s"} pending)"
                else "Will submit when online"
                Text(base, style = MaterialTheme.typography.bodySmall, color = Color(0xFFEF6C00))
            }
            SubmissionState.failed -> Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.ReportProblem, contentDescription = null, tint = MaterialTheme.colorScheme.error, modifier = Modifier.size(16.dp))
                Spacer(Modifier.size(6.dp))
                val label = submission.lastError ?: "Submission failed."
                Text(label, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
            }
        }
        Spacer(Modifier.size(4.dp))
        Row {
            TextButton(onClick = onTap) { Text("Actions") }
        }
    }
}

private fun performEdit(
    target: PendingSubmission,
    queue: SubmissionQueue?,
    draftStore: DraftStore?,
    onOpenEdit: (String) -> Unit,
): Unit? {
    if (queue == null || draftStore == null) return null
    val payload = queue.takeForEdit(target.id, destinationDirectory = draftStore.photosDir()) ?: return null
    val blob = payload.draftSnapshot
    if (blob == null) {
        queue.restore(payload, photoDirectory = draftStore.photosDir())
        return null
    }
    val draft = runCatching {
        DraftStore.json.decodeFromString(Draft.serializer(), String(blob, Charsets.UTF_8))
    }.getOrNull() ?: run {
        queue.restore(payload, photoDirectory = draftStore.photosDir())
        return null
    }
    draftStore.save(draft)
    onOpenEdit(draft.roadId)
    return Unit
}
