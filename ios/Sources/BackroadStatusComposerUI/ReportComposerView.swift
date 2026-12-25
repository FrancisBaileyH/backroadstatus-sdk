import SwiftUI
import UIKit
import PhotosUI
import OSLog
import BackroadStatusCore
import BackroadStatusMapKit

/// Mirrors the behavior of condition-slider.js from the web form, minus the
/// live map-preview updates. User selects conditions from a dropdown; each
/// pick adds a handle to the slider. Handles can be dragged to reposition.
/// Chips below the slider show each condition in order; tapping the × on a
/// chip removes that condition (merges neighbors if they match).
///
/// Submit builds the ordered `conditionRatings` array; UNKNOWN is auto-prepended
/// at the start handle's point if the user started past 0 m.
///
/// Generic over the host-supplied map view so the composer stays
/// map-SDK-agnostic. The `mapBuilder` closure produces a `View` that
/// hosts a native map and calls `ComposerMapBinding.onReady` with a
/// `MapProvider` the composer's `ComposerMapDriver` drives.
struct ReportComposerView<Map: View>: View {
    /// Current road the composer is anchored to. Starts at whatever the
    /// consumer passed to `init(roadId:)` and may be swapped at runtime when
    /// the user chooses to resume a draft that belongs to a different road.
    @State private var roadId: String
    let mapStyleURL: URL
    let mapBuilder: (ComposerMapBinding) -> Map
    /// Non-nil when the composer was opened to edit an existing pending
    /// submission. Triggers a third "Revert" option in the Cancel
    /// confirmation dialog that calls this to put the original queue
    /// entry back as-is. Nil for fresh-create flows.
    let onRevert: (() -> Void)?

    /// Fired after the composer has accepted a submission — completed,
    /// queued-for-later, or an edit saved — immediately before the
    /// composer dismisses itself. Lets hosts surface their own
    /// post-submit UI (toast, haptic, refresh) without needing to observe
    /// SubmissionQueue directly.
    let onSubmit: (() -> Void)?

    /// Non-nil when editing an already-submitted bulletin (vs a queued /
    /// drafted one). In this mode the composer seeds from the bulletin,
    /// skips draft persistence, and Submit PUTs directly through the
    /// SDK — no submission queue, online-only.
    let editingBulletin: Bulletin?

    private var isEditing: Bool { editingBulletin != nil }

    @Environment(\.dismiss) private var dismiss

    /// True while the "Sign in to continue" alert is visible. Set when the
    /// composer discovers there's no auth session — either because the user
    /// never signed in, or because the SDK's 401-retry path exhausted the
    /// refresh token mid-request and cleared local state. The composer keeps
    /// showing whatever cached geometry it had so the UX degrades to
    /// "loading + prompt" instead of "error card you can't act on".
    @State private var showSignInPrompt: Bool = false

    /// Drives the inline map view: installs layers, diff-pushes markers,
    /// runs the tile-stitching poll. Attached once the adapter calls
    /// `binding.onReady(_:)` with a `MapProvider`.
    @StateObject private var mapDriver = ComposerMapDriver()

    @State private var roadName: String
    @State private var description: String = ""
    @State private var reportDate: Date = Date()
    @State private var startStep: CGFloat = 0
    @State private var conditions: [ConditionEntry] = []
    @State private var sliderValues: [CGFloat] = [0]
    @State private var busy: Bool = false
    @State private var errorMessage: String?
    /// Friendly, user-facing message when `loadFullRoad` finished with
    /// neither a cached nor live `RoadDetail`. Non-nil surfaces the
    /// inline error card in the Conditions section where the loading
    /// spinner would otherwise sit. Cleared the moment any source lands.
    @State private var roadLoadError: String?
    @State private var submittedId: String?
    @State private var queuedMessage: String?
    @ObservedObject private var submissionQueue = SubmissionQueue.shared
    @ObservedObject private var draftStore = DraftStore.shared

    /// Stable idempotency key across this draft's lifetime. Fresh UUID on a
    /// blank composer; overwritten from the stored draft on resume so a
    /// queued submission can retry forever without creating duplicates.
    @State private var clientSubmissionId: String = UUID().uuidString
    /// Existing draft id (preserved across saves) and when it was first
    /// created. Set from storage on resume; stay at these defaults on a
    /// blank composer until the first save.
    @State private var draftId: UUID = UUID()
    @State private var draftCreatedAt: Date = Date()
    /// True once we know this composer "owns" the single draft slot. False
    /// when an existing draft belongs to a different road — we don't
    /// overwrite the other road's work until the user explicitly discards.
    @State private var draftActive: Bool = false
    /// Pending debounced disk write; swapped on each change to coalesce
    /// rapid keystrokes into one write.
    @State private var pendingDraftSave: DispatchWorkItem?
    /// Road detail currently cached into the draft. Non-nil once a live
    /// fetch has succeeded (or we loaded one from the resumed draft),
    /// at which point save-and-resume works offline.
    @State private var cachedRoadDetail: RoadDetail?
    /// Toggled when the user taps Cancel with in-progress work — surfaces a
    /// confirmation dialog so they can pick "Save for later" vs "Discard".
    @State private var showCancelDialog: Bool = false
    @State private var geometry: RoadGeometry
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var photos: [DraftPhotoState] = []
    @State private var discoveredFeatures: [RoadFeatureDetail] = []
    @State private var featureStatuses: [String: FeatureStatus] = [:]
    /// New type the user picked for a Changed feature (keyed by feature id).
    /// Nil / missing means "keep the original type". Only consulted when the
    /// feature's status is `.changed` and its type has transition options.
    @State private var featureChangeTypes: [String: String] = [:]
    /// Comment the user typed for a Changed feature (keyed by feature id).
    @State private var featureChangeComments: [String: String] = [:]
    /// Tracks the "No longer present" toggle inside the Changed flow.
    /// Keyed by feature id; missing / false both mean "still there."
    @State private var featureRemoved: [String: Bool] = [:]
    @State private var createdFeatures: [CreatedFeature] = []
    /// Live feature ids that the server *originally* came from a
    /// `created=true` featureUpdate on the bulletin being edited. They
    /// now exist as live PathFeatures (and would otherwise land in
    /// `discoveredFeatures` via `applyRoadDetail`), but the composer
    /// surfaces them in the `createdFeatures` section so the edit view
    /// matches what the user submitted. Filtered out of `mergeFeatures`.
    @State private var editCreatedFeatureIds: Set<String> = []
    /// Photos the user has attached to individual features. Keyed by the
    /// discovered feature's id, or by the created feature's
    /// `id.uuidString`. Each row goes through the same eager-upload
    /// pipeline as bulletin-level photos. Capped at `Composer.maxFeaturePhotos`
    /// per feature.
    @State private var featurePhotos: [String: [DraftPhotoState]] = [:]
    /// Feature currently receiving photos from PhotosPicker — set when the
    /// user taps "Add photo" on a specific feature row so the picker-item
    /// callback knows which bucket to deposit into.
    @State private var photoPickerFeatureKey: String?
    @State private var featurePickerItems: [PhotosPickerItem] = []
    /// Discovered / created feature rows the user has tapped open for the
    /// accordion drawer. For discovered features: feature.id. For
    /// created features: UUID string. Independent of selection status.
    /// At most one feature's drawer is open at a time — picking a status
    /// on another row (or tapping it) collapses the previous one.
    @State private var expandedFeatureKey: String?
    @State private var showAddFeatureSheet: Bool = false
    @State private var showConditionsInfo: Bool = false
    /// Modes of travel the user ticked for this trip. Optional; capped at
    /// `Composer.maxVehicles`. Order preserved so chips render in the order
    /// the user picked them.
    @State private var vehicles: [VehicleCategory] = []
    /// Current road conditions as of the time the API returned them. Powers
    /// verify mode's client-side conditionRatings computation — binding the
    /// user's "conditions unchanged" answer to what they saw on the map,
    /// not what the server happens to have when the request is processed.
    @State private var roadConditions: [RoadConditionPoint] = []
    @State private var verifyMode: Bool = false
    @State private var verifyValues: [CGFloat] = [0, 0]

    // Composer tunables. Stored on the non-generic `Composer` enum below
    // because Swift doesn't allow static stored properties on generic
    // types — the composer became `<Map: View>` when we abstracted the
    // map backend.

    /// Slider is step-index based, matching condition-slider.js on the web:
    /// values 0 … (coords.count - 1), one position per road coord.
    private var hasGeometry: Bool {
        geometry.coordinates.count >= Int(Composer.marginSteps + 1)
    }

    private var maxStepIndex: CGFloat {
        guard !geometry.coordinates.isEmpty else { return 0 }
        return CGFloat(geometry.coordinates.count - 1)
    }

    init(
        roadId: String,
        mapStyleURL: URL,
        onRevert: (() -> Void)? = nil,
        editing: Bulletin? = nil,
        onSubmit: (() -> Void)? = nil,
        @ViewBuilder mapBuilder: @escaping (ComposerMapBinding) -> Map
    ) {
        _roadId = State(initialValue: roadId)
        self.mapStyleURL = mapStyleURL
        self.onRevert = onRevert
        self.editingBulletin = editing
        self.onSubmit = onSubmit
        self.mapBuilder = mapBuilder
        _roadName = State(initialValue: editing?.pathName ?? "")
        // Geometry starts empty. `loadFullRoad()` populates it from
        // `GeometryStore` (pre-downloaded with the offline pack) on cache
        // hit, then background-refreshes from the live API.
        _geometry = State(initialValue: RoadGeometry(coordinates: [], cumulativeDistances: []))
        _sliderValues = State(initialValue: [0])
    }

    @MainActor
    private func loadFullRoad() async {
        // Pre-downloaded offline geometry first — carries canonical coords,
        // so condition-rating points we build from this match the server's
        // record exactly. Doesn't preempt the API: even on a cache hit we
        // refresh in the background to pick up any condition / feature
        // changes since the pack was downloaded.
        if let cached = BackroadStatus.shared.cachedRoad(id: roadId) {
            applyRoadDetail(cached)
            roadLoadError = nil
        }
        // Signed-out openers get the auth prompt instead of firing a doomed
        // API call. Keeps the composer visible (with cached geometry if any)
        // and lets the alert carry the "sign in to continue" action.
        guard BackroadStatus.shared.isAuthenticated else {
            showSignInPrompt = true
            return
        }
        do {
            let detail = try await BackroadStatus.shared.road(id: roadId)
            applyRoadDetail(detail)
            roadLoadError = nil
        } catch {
            BackroadStatusLog.composer.error("API road fetch failed: \(error.localizedDescription, privacy: .public) — isAuthenticated=\(BackroadStatus.shared.isAuthenticated, privacy: .public) isAuthFailure=\(Self.isAuthFailure(error), privacy: .public)")
            // Any auth-flavored failure → prompt sign-in rather than drop an
            // unactionable error card. Covers: the SDK clearing state after
            // a terminal invalid_grant (isAuthenticated becomes false), *and*
            // the softer failure modes where AppAuth's error delegate
            // doesn't fire — refresh hit a 500 / network blip / non-standard
            // oauth error — so isAuthenticated stays true but the user still
            // can't make authed calls.
            if Self.isAuthFailure(error) || !BackroadStatus.shared.isAuthenticated {
                showSignInPrompt = true
                return
            }
            // Non-auth failures: only surface the error if we have nothing
            // to work with. A cache hit that just failed to refresh isn't
            // an error state — the user can still compose against the
            // cached snapshot.
            if !hasGeometry {
                roadLoadError = Self.friendlyRoadLoadError(error)
            }
        }
    }

    /// True for errors that mean "you need to re-authenticate", regardless of
    /// whether the SDK has already cleared local auth state. Split out so
    /// the catch block doesn't have to re-derive the matcher inline.
    private static func isAuthFailure(_ error: Error) -> Bool {
        guard let api = error as? BackroadStatusError else { return false }
        switch api {
        case .notAuthenticated, .oauthFailed:
            return true
        case .apiError(let status, _):
            return status == 401 || status == 403
        case .simulatedOffline, .notConfigured:
            return false
        }
    }

    /// Dismisses the composer when the user cancels the sign-in prompt. Uses
    /// the Environment dismiss action so the containing sheet /
    /// NavigationLink closes naturally — host apps don't need to wire
    /// anything up.
    @MainActor
    private func cancelSignIn() {
        dismiss()
    }

    /// Resolves AppAuth's presenting-VC anchor from the composer's SwiftUI
    /// context and runs the OAuth flow. On success, retries `loadFullRoad()`
    /// so the composer transitions from "prompt" straight to "loaded". On
    /// any failure — user cancelled the OAuth sheet, network died,
    /// anything — we close the composer: looping the alert on an unhappy
    /// path feels hostile and the host app can re-present the composer if
    /// the user asks again.
    @MainActor
    private func beginSignIn() async {
        guard let presenter = BackroadStatus.topmostPresentingViewController() else {
            cancelSignIn()
            return
        }
        do {
            try await BackroadStatus.shared.signIn(presenting: presenter)
            await loadFullRoad()
        } catch {
            BackroadStatusLog.composer.error("Sign-in failed: \(error.localizedDescription, privacy: .public)")
            cancelSignIn()
        }
    }

    /// Turns the underlying SDK error into something actionable for the
    /// composer's inline "couldn't load road" indicator. Mirrors the
    /// shape of `friendlySubmitError` but with messaging about *reading*
    /// the road rather than submitting a bulletin.
    private static func friendlyRoadLoadError(_ error: Error) -> String {
        if let api = error as? BackroadStatusError {
            switch api {
            case .apiError(let status, _):
                switch status {
                case 401, 403: return "You're not authorized to view this road. Try signing in again."
                case 404: return "This road couldn't be found."
                case 400..<500: return "The server couldn't return this road. Try again shortly."
                case 500..<600: return "The server ran into a problem loading this road. Try again shortly."
                default: return "Couldn't load this road. Check your connection and try again."
                }
            case .notAuthenticated: return "You're not signed in."
            case .simulatedOffline, .notConfigured, .oauthFailed:
                return api.errorDescription ?? error.localizedDescription
            }
        }
        // URLSession offline / timeout errors flow through here. The
        // "can't reach the server" message is right for both.
        return "Couldn't reach the server to load this road. Download the area for offline use, or try again when you're online."
    }

    /// Centralized road-detail application so cached (draft) and live (API)
    /// sources update the same state. Called from `loadFullRoad` on API
    /// success and from `applyDraft` when resuming with a snapshot.
    @MainActor
    private func applyRoadDetail(_ detail: RoadDetail) {
        if roadName.isEmpty || roadName != detail.name { roadName = detail.name }
        adopt(RoadGeometry.from(coordinates: detail.coordinates))
        mergeFeatures(detail.features)
        roadConditions = detail.conditions
        cachedRoadDetail = detail
        // Edit-mode: resolve the bulletin's rating points into step
        // indices now that geometry is available.
        seedConditionsFromBulletinIfNeeded()
    }

    /// Union-by-id merge of newly-discovered features with whatever we already
    /// have. Both the API fetch and the mini-map's tile query feed through here.
    @MainActor
    private func mergeFeatures(_ newFeatures: [RoadFeatureDetail]) {
        var byId: [String: RoadFeatureDetail] = [:]
        for f in discoveredFeatures { byId[f.id] = f }
        var added = 0
        for f in newFeatures where byId[f.id] == nil {
            // Edit-mode: features that were created by the bulletin
            // being edited live in `createdFeatures`, not here.
            if editCreatedFeatureIds.contains(f.id) { continue }
            byId[f.id] = f
            added += 1
        }
        if added > 0 {
            discoveredFeatures = Array(byId.values).sorted { $0.displayName < $1.displayName }
        }
    }

    @MainActor
    private func adopt(_ newGeometry: RoadGeometry) {
        guard newGeometry.coordinates.count > geometry.coordinates.count else { return }
        geometry = newGeometry
        // Keep verify handles inside the new coord range. First time we get
        // geometry, seed the second handle at the midpoint — that's usually
        // closer to what the user wants to express than "I drove the whole
        // thing," and gives them a natural starting point to drag from.
        let maxIdx = max(0, CGFloat(newGeometry.coordinates.count - 1))
        if verifyValues == [0, 0] {
            verifyValues = [0, (maxIdx / 2).rounded()]
        } else {
            verifyValues = verifyValues.map { min($0, maxIdx) }
        }
    }

    private var canSubmit: Bool {
        // Don't require photos to have landed on the server — the queue
        // handles pending uploads. Do block while any photo is actively
        // uploading so we don't race the queue into double-uploading the
        // same bytes.
        let captionsOk = photos.allSatisfy { Composer.captionRange.contains($0.caption.count) }
        let nothingInFlight = photos.allSatisfy { !$0.isUploading }
        // Edit mode: PUT is online-only and the body must carry a
        // reference per photo, so hold Submit until every row is
        // uploaded AND the network is up.
        if isEditing {
            guard submissionQueue.isNetworkAvailable else { return false }
            let allReferenced = photos.allSatisfy { $0.reference != nil }
            return description.count >= 8
                && captionsOk
                && nothingInFlight
                && allReferenced
                && allFeaturePhotosReferenced
                && !busy
                && submittedId == nil
        }
        return description.count >= 8
            && captionsOk
            && nothingInFlight
            && !busy
            && submittedId == nil
            && queuedMessage == nil
    }

    private var submitButtonLabel: String {
        if busy { return isEditing ? "Saving…" : "Submitting…" }
        return isEditing ? "Save" : "Submit"
    }

    // maxPhotos lives on `Composer` below — see comment above.

    /// Dropdown excludes only the *last* picked condition — contiguous
    /// duplicates aren't allowed (good → good), but repeats with another
    /// condition between are fine (good → degraded → good).
    private var pickableConditions: [Condition] {
        let last = conditions.last?.condition
        return Condition.userPickable.filter { $0 != last }
    }

    private var canAddMore: Bool {
        guard hasGeometry else { return false }
        guard conditions.count < Composer.maxConditions else { return false }
        guard !pickableConditions.isEmpty else { return false }
        let lastStep = conditions.last?.step ?? startStep
        return lastStep + Composer.marginSteps <= maxStepIndex
    }

    var body: some View {
        NavigationStack {
            composerContent
            .navigationTitle(isEditing ? "Edit bulletin" : "Create report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { handleCancelTap() }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitButtonLabel) {
                        Task { await submit() }
                    }
                    .disabled(!canSubmit)
                }
                // TextEditor swallows scroll gestures, so .scrollDismissesKeyboard
                // doesn't reach it. A Done button on the keyboard accessory bar
                // gives every text field a reliable escape hatch.
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil, from: nil, for: nil
                        )
                    }
                }
            }
            .confirmationDialog(
                "Save your work?",
                isPresented: $showCancelDialog,
                titleVisibility: .visible
            ) {
                Button("Save for later") { saveDraftAndDismiss() }
                Button("Discard draft", role: .destructive) {
                    discardDraft()
                    dismiss()
                }
                Button("Keep editing", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private var composerContent: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        // Edge-to-edge map — pulled out of the grouped-section
                        // helper below so it bleeds to the screen edges.
                        // The host-supplied `mapBuilder` returns a view that
                        // wraps its native map SDK and hands the composer's
                        // driver a MapProvider via binding.onReady.
                        mapBuilder(ComposerMapBinding(
                            styleURL: mapStyleURL,
                            onReady: { [weak mapDriver] provider in
                                mapDriver?.attach(provider: provider, pathId: roadId)
                                mapDriver?.updateCoordinates(geometry.coordinates, conditions: previewConditions)
                                mapDriver?.updateSliderMarkers(sliderMarkers)
                                mapDriver?.updateCreatedFeatureMarkers(createdFeatureMarkers)
                                // Surface the native user-location puck so
                                // the user can orient themselves while
                                // picking conditions. Camera stays on the
                                // road — the puck is display-only.
                                provider.setUserLocationEnabled(true)
                            }
                        ))
                        .frame(width: geo.size.width, height: geo.size.height * 0.5)
                        .onChange(of: geometry.coordinates) { _ in
                            mapDriver.updateCoordinates(geometry.coordinates, conditions: previewConditions)
                        }
                        .onChange(of: previewConditions) { newConditions in
                            mapDriver.updateCoordinates(geometry.coordinates, conditions: newConditions)
                        }
                        .onChange(of: sliderMarkers) { newMarkers in
                            mapDriver.updateSliderMarkers(newMarkers)
                        }
                        .onChange(of: createdFeatureMarkers) { newFeatures in
                            mapDriver.updateCreatedFeatureMarkers(newFeatures)
                        }

                        VStack(spacing: 24) {
                            if let err = errorMessage {
                                submitErrorCard(err)
                                    .id(Composer.submitErrorAnchorId)
                                    .transition(.opacity)
                            }

                            groupedSection("Road") {
                                Text(roadName.isEmpty ? "Loading…" : roadName).font(.headline)
                            }

                            conditionsSection

                            groupedSection("Report date") {
                                DatePicker("Date", selection: $reportDate, in: ...Date(), displayedComponents: .date)
                            }

                            groupedSection("Description", footer: {
                                Text("At least 8 characters. 1000 max.")
                                    .foregroundStyle(description.count < 8 ? .red : .secondary)
                            }) {
                                ZStack(alignment: .topLeading) {
                                    TextEditor(text: $description)
                                        .frame(minHeight: 140)
                                        .scrollContentBackground(.hidden)
                                    if description.isEmpty {
                                        Text("Describe the road conditions you found…")
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 8)
                                            .allowsHitTesting(false)
                                    }
                                }
                            }

                            vehiclesSection

                            featuresSection

                            photosSection

                            if submittedId != nil {
                                Label("Report submitted", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 16)
                            }

                            if let message = queuedMessage {
                                Label(message, systemImage: "arrow.up.circle.badge.clock")
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 16)
                            }

                            draftFooter
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 20)
                        .animation(.easeInOut(duration: 0.2), value: errorMessage)
                    }
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !submissionQueue.isNetworkAvailable {
                        offlineBanner
                    }
                }
                .onChange(of: errorMessage) { newValue in
                    guard newValue != nil else { return }
                    // Let the card insert first, then scroll it just below the
                    // map so the whole error is visible.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(Composer.submitErrorAnchorId, anchor: .top)
                        }
                    }
                }
            }
            .interactiveDismissDisabled(busy)
            .task {
                loadDraftIfAny()
                await loadFullRoad()
            }
            .alert("Sign in to continue", isPresented: $showSignInPrompt) {
                Button("Cancel", role: .cancel) { cancelSignIn() }
                Button("Sign In") { Task { await beginSignIn() } }
            } message: {
                Text("You need to be signed in to view road details and submit a bulletin.")
            }
            .onChange(of: draftFingerprint) { _ in
                scheduleDraftSave()
            }
            .onChange(of: roadId) { _ in
                Task { await loadFullRoad() }
            }
            .onChange(of: submissionQueue.isNetworkAvailable) { online in
                if online { reuploadPendingPhotosIfOnline() }
            }
            .onChange(of: featurePickerItems) { items in
                guard !items.isEmpty, let key = photoPickerFeatureKey else { return }
                Task { await ingestFeaturePhotos(key: key, items: items) }
            }
            .sheet(isPresented: $showAddFeatureSheet) {
                AddFeatureView(
                    pathId: roadId,
                    mapStyleURL: mapStyleURL,
                    roadCoordinates: geometry.coordinates,
                    roadConditions: roadConditions,
                    existingFeatures: createdFeatureMarkers,
                    onSave: { feature in
                        createdFeatures.append(feature)
                        // Open the new row so the user can immediately
                        // add a comment and photos — the sheet used to
                        // collect the comment itself.
                        expandedFeatureKey = feature.id.uuidString
                    },
                    mapBuilder: mapBuilder
                )
            }
            .sheet(isPresented: $showConditionsInfo) {
                ConditionsInfoSheet()
            }
        }
    }

    // MARK: Map markers

    /// Server conditions merged with the user's live slider state so the
    /// focused-path overlay reflects their in-progress edits. Verify mode
    /// doesn't edit conditions, so it falls through to the server set.
    /// See `ComposerMapLayers.mergeConditionsForPreview` for the semantics.
    private var previewConditions: [RoadConditionPoint] {
        guard hasGeometry, !verifyMode else { return roadConditions }
        return ComposerMapLayers.mergeConditionsForPreview(
            existing: roadConditions,
            updated: sliderConditionPoints,
            coords: geometry.coordinates
        )
    }

    /// Slider state projected into the same `RoadConditionPoint` shape the
    /// server emits, so the merge compares apples to apples. Same leading-
    /// UNKNOWN rule as `buildConditionRatings` — a non-UNKNOWN first entry
    /// with `startStep > 0` implies an UNKNOWN stretch from road-start up
    /// to `startStep`.
    private var sliderConditionPoints: [RoadConditionPoint] {
        guard hasGeometry, !conditions.isEmpty else { return [] }
        var points: [RoadConditionPoint] = []
        let firstIsUnknown = conditions.first?.condition == .unknown
        if startStep > 0, !firstIsUnknown, let startCoord = coord(atStep: Int(startStep)) {
            points.append(RoadConditionPoint(point: startCoord, condition: Condition.unknown.rawValue))
        }
        for entry in conditions {
            guard let c = coord(atStep: Int(entry.step)) else { continue }
            points.append(RoadConditionPoint(point: c, condition: entry.condition.rawValue))
        }
        return points
    }

    /// Mirrors `setSliderMarker(...)` in condition-slider.js: one marker per
    /// condition handle, plus a start marker colored with the first
    /// condition's color. In verify mode it degenerates to two gray markers
    /// at the drove-from / drove-to points.
    private var sliderMarkers: [SliderMarker] {
        guard hasGeometry else { return [] }
        if verifyMode {
            guard verifyValues.count == 2 else { return [] }
            var markers: [SliderMarker] = []
            if let from = coord(atStep: Int(verifyValues[0])) {
                markers.append(SliderMarker(id: "verify-from", position: from, color: .systemBlue))
            }
            if let to = coord(atStep: Int(verifyValues[1])) {
                markers.append(SliderMarker(id: "verify-to", position: to, color: .systemBlue))
            }
            return markers
        }
        guard !conditions.isEmpty else { return [] }
        var markers: [SliderMarker] = []
        if let startColor = conditions.first?.condition.uiColor,
           let startPos = coord(atStep: Int(startStep)) {
            markers.append(SliderMarker(id: "start", position: startPos, color: startColor))
        }
        for entry in conditions {
            guard let pos = coord(atStep: Int(entry.step)) else { continue }
            markers.append(SliderMarker(id: entry.id.uuidString, position: pos, color: entry.condition.uiColor))
        }
        return markers
    }

    // MARK: Features

    /// One row in the merged features list — either a discovered feature from
    /// the server or one the user placed via Add Feature. Keeping them in a
    /// single enum lets us sort + render both kinds in a single pass so a
    /// user-added feature at 0.8 km appears above a discovered one at 1.2 km.
    private enum FeatureRow: Identifiable {
        case discovered(RoadFeatureDetail)
        case created(CreatedFeature)

        var id: String {
            switch self {
            case .discovered(let f): return "d-\(f.id)"
            case .created(let f):    return "c-\(f.id.uuidString)"
            }
        }

        var position: [Double] {
            switch self {
            case .discovered(let f): return f.position
            case .created(let f):    return f.position
            }
        }
    }

    /// Discovered + user-created features, sorted by distance along the road.
    /// Features whose coord isn't found in `geometry.coordinates` (shouldn't
    /// happen in practice) sink to the end so they still render.
    private var orderedFeatureRows: [FeatureRow] {
        let rows = discoveredFeatures.map(FeatureRow.discovered) + createdFeatures.map(FeatureRow.created)
        guard hasGeometry else { return rows }
        return rows.sorted { distanceOrderIndex(for: $0.position) < distanceOrderIndex(for: $1.position) }
    }

    private func distanceOrderIndex(for position: [Double]) -> Int {
        geometry.coordinates.firstIndex(where: { $0 == position }) ?? Int.max
    }

    /// Positions + types of user-created features, flattened to a tiny value
    /// type the map coordinators can diff. Passed to both the composer's
    /// mini-map preview and the Add Feature sheet's picker map so the user
    /// can see what they've already placed.
    private var createdFeatureMarkers: [PlacedFeatureMarker] {
        createdFeatures.map { PlacedFeatureMarker(id: $0.id.uuidString, typeName: $0.type.rawValue, position: $0.position) }
    }

    @ViewBuilder
    private var featuresSection: some View {
        groupedSection("Road Features", footer: {
            if discoveredFeatures.isEmpty && createdFeatures.isEmpty {
                Text("Add gates, bridges, or warnings you came across on this road.")
            } else if !discoveredFeatures.isEmpty {
                Text("Mark each discovered feature as you verified it, or pick Changed to update its type / add a comment.")
            } else {
                Text("New features will be submitted with your report.")
            }
        }) {
            ForEach(Array(orderedFeatureRows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider() }
                switch row {
                case .discovered(let feature):
                    discoveredFeatureRow(feature: feature)
                case .created(let feature):
                    createdFeatureRow(feature: feature)
                }
            }

            if !orderedFeatureRows.isEmpty {
                Divider()
            }
            Button {
                showAddFeatureSheet = true
            } label: {
                Label("Add Feature", systemImage: "plus.circle")
            }
            .disabled(!hasGeometry)
        }
    }

    @ViewBuilder
    private func createdFeatureRow(feature: CreatedFeature) -> some View {
        let key = feature.id.uuidString
        let isExpanded = expandedFeatureKey == key
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    toggleExpanded(key)
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        feature.type.icon
                            .resizable()
                            .scaledToFit()
                            .frame(width: 24, height: 24)
                        featureTitleLine(
                            name: feature.type.displayName,
                            position: feature.position,
                            badge: "New",
                            badgeColor: .green
                        )
                        .layoutPriority(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
                Button {
                    featurePhotos.removeValue(forKey: key)
                    if expandedFeatureKey == key { expandedFeatureKey = nil }
                    createdFeatures.removeAll { $0.id == feature.id }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            if isExpanded {
                createdFeatureCommentEditor(for: feature.id)
                featurePhotosEditor(key: key)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: expandedFeatureKey)
    }

    /// Multi-line comment editor for a user-created feature. Writes
    /// directly back into the `CreatedFeature` entry so `buildFeatureUpdates`
    /// picks it up at submit time.
    @ViewBuilder
    private func createdFeatureCommentEditor(for featureId: UUID) -> some View {
        let binding = Binding<String>(
            get: {
                createdFeatures.first(where: { $0.id == featureId })?.comment ?? ""
            },
            set: { newValue in
                guard let idx = createdFeatures.firstIndex(where: { $0.id == featureId }) else { return }
                createdFeatures[idx].comment = String(newValue.prefix(200))
            }
        )
        ZStack(alignment: .topLeading) {
            TextEditor(text: binding)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 84)
                .font(.footnote)
            if binding.wrappedValue.isEmpty {
                Text("Describe the feature…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 14)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func discoveredFeatureRow(feature: RoadFeatureDetail) -> some View {
        let status = featureStatuses[feature.id] ?? .unverified
        let options = FeatureTransition.options(for: feature.type)
        let isManaged = FeatureIcon.isManaged(feature.type)
        // In .changed state the icon tracks the user's current type pick so
        // the row reflects the transition immediately (e.g. open-gate ↔
        // locked-gate glyph swap on toggle). Falls back to the original
        // type for every other state.
        let effectiveType = (status == .changed)
            ? (featureChangeTypes[feature.id] ?? feature.type)
            : feature.type
        let isExpanded = expandedFeatureKey == feature.id

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    guard !isManaged else { return }
                    toggleExpanded(feature.id)
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        FeatureIcon.image(for: effectiveType)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 24, height: 24)
                        featureTitleLine(
                            name: feature.displayName,
                            position: feature.position,
                            strikethrough: featureRemoved[feature.id] ?? false
                        )
                        .layoutPriority(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isManaged)
                Spacer(minLength: 4)
                Picker("", selection: Binding(
                    get: {
                        FeaturePickerOption.from(
                            status: featureStatuses[feature.id] ?? .unverified,
                            removed: featureRemoved[feature.id] ?? false
                        )
                    },
                    set: { picked in
                        let resolved = picked.storage
                        featureStatuses[feature.id] = resolved.status
                        featureRemoved[feature.id] = resolved.removed
                        // Opening this row as part of the selection keeps
                        // only one drawer open at a time — picking another
                        // feature's status collapses the previous one.
                        if resolved.status != .unverified {
                            expandedFeatureKey = feature.id
                        }
                    }
                )) {
                    ForEach(FeaturePickerOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(isManaged)
            }

            // Description is deliberately omitted from the collapsed
            // state — users see it inline inside the drawer (disabled
            // field for Didn't See, placeholder for No Change). Keeping
            // it out here avoids duplication and tightens the row.

            let isRemoved = featureRemoved[feature.id] ?? false
            // Drawer is meaningful for Didn't See, No Change, and
            // Changed. Not Present / managed features stay collapsed.
            let drawerVisible = isExpanded && !isManaged && !isRemoved

            if drawerVisible {
                switch status {
                case .unverified:
                    // Didn't See: show the stored description read-only.
                    // No comment editor, no photos — the user's assertion
                    // is just "I didn't lay eyes on it."
                    disabledDescriptionField(feature.description)
                case .verified:
                    // No Change: comment field pre-populated as a
                    // placeholder with the current description, so the
                    // user can either leave it or append context. Photos
                    // are allowed.
                    commentEditor(for: feature.id, placeholder: feature.description)
                    featurePhotosEditor(key: feature.id)
                case .changed:
                    if let options {
                        Picker("New Status", selection: Binding(
                            get: { featureChangeTypes[feature.id] ?? feature.type },
                            set: { featureChangeTypes[feature.id] = $0 }
                        )) {
                            ForEach(options) { opt in
                                Text(opt.displayName).tag(opt.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    commentEditor(for: feature.id)
                    featurePhotosEditor(key: feature.id)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: expandedFeatureKey)
    }

    @ViewBuilder
    private func disabledDescriptionField(_ description: String?) -> some View {
        TextEditor(text: .constant(description ?? "No description."))
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(minHeight: 60)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .disabled(true)
            .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
    }

    /// Reusable per-feature photo picker. Backed by `featurePhotos[key]`;
    /// uploads happen eagerly through the same path as bulletin photos.
    @ViewBuilder
    private func featurePhotosEditor(key: String) -> some View {
        let rows = featurePhotos[key] ?? []
        let remaining = max(0, Composer.maxFeaturePhotos - rows.count)
        VStack(alignment: .leading, spacing: 8) {
            PhotosPicker(
                selection: Binding(
                    get: { photoPickerFeatureKey == key ? featurePickerItems : [] },
                    set: { items in
                        photoPickerFeatureKey = key
                        featurePickerItems = items
                    }
                ),
                maxSelectionCount: remaining,
                matching: .images,
                photoLibrary: .shared()
            ) {
                Label("Add Photos", systemImage: "photo.on.rectangle.angled")
            }
            .disabled(rows.count >= Composer.maxFeaturePhotos)

            Text(rows.count >= Composer.maxFeaturePhotos
                 ? "Maximum of \(Composer.maxFeaturePhotos) photos per feature."
                 : "Up to \(Composer.maxFeaturePhotos) photos per feature.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(rows) { photo in
                featurePhotoRow(key: key, photo: photo)
            }
        }
    }

    /// Binding into `featurePhotos[key]` targeting a specific photo id.
    /// Lets the shared `photoRow` layout reach into the nested dict the
    /// same way it reaches into the top-level `photos` array.
    private func featurePhotoBinding(key: String, photoId: UUID) -> Binding<DraftPhotoState>? {
        guard let idx = featurePhotos[key]?.firstIndex(where: { $0.id == photoId }) else { return nil }
        return Binding<DraftPhotoState>(
            get: { featurePhotos[key]![idx] },
            set: { newValue in
                guard var list = featurePhotos[key], list.indices.contains(idx) else { return }
                list[idx] = newValue
                featurePhotos[key] = list
            }
        )
    }

    @ViewBuilder
    private func featurePhotoRow(key: String, photo: DraftPhotoState) -> some View {
        if let binding = featurePhotoBinding(key: key, photoId: photo.id) {
            photoRow(
                photo: binding,
                onRemove: { removeFeaturePhoto(key: key, photoId: photo.id) },
                captionRequired: false
            )
        }
    }

    private func toggleExpanded(_ key: String) {
        if expandedFeatureKey == key {
            expandedFeatureKey = nil
        } else {
            expandedFeatureKey = key
        }
    }

    @MainActor
    private func ingestFeaturePhotos(key: String, items: [PhotosPickerItem]) async {
        var list = featurePhotos[key] ?? []
        for item in items where list.count < Composer.maxFeaturePhotos {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let photoId = UUID()
            draftStore.writePhoto(id: photoId, data: data)
            var draft = DraftPhotoState(id: photoId, data: data, caption: "")
            if submissionQueue.isNetworkAvailable {
                draft.isUploading = true
            }
            list.append(draft)
            if submissionQueue.isNetworkAvailable {
                Task { await uploadFeaturePhoto(key: key, draftId: photoId, data: data) }
            }
        }
        featurePhotos[key] = list
        featurePickerItems = []
        photoPickerFeatureKey = nil
    }

    @MainActor
    private func uploadFeaturePhoto(key: String, draftId: UUID, data: Data) async {
        do {
            let photo = try await BackroadStatus.shared.uploadDraftPhoto(data)
            if var list = featurePhotos[key],
               let idx = list.firstIndex(where: { $0.id == draftId }) {
                list[idx].reference = photo.reference
                list[idx].uploadError = nil
                list[idx].isUploading = false
                featurePhotos[key] = list
            }
        } catch {
            BackroadStatusLog.composer.error("Feature photo \(draftId, privacy: .public) upload failed: \(error.localizedDescription, privacy: .public)")
            if var list = featurePhotos[key],
               let idx = list.firstIndex(where: { $0.id == draftId }) {
                list[idx].uploadError = error.localizedDescription
                list[idx].isUploading = false
                featurePhotos[key] = list
            }
        }
    }

    private func removeFeaturePhoto(key: String, photoId: UUID) {
        guard var list = featurePhotos[key] else { return }
        list.removeAll { $0.id == photoId }
        featurePhotos[key] = list
        draftStore.removePhoto(id: photoId)
    }

    // MARK: Photos

    @ViewBuilder
    private var photosSection: some View {
        groupedSection("Photos", footer: {
            if photos.contains(where: { $0.uploadError != nil }) {
                Text("Fix the failed uploads or remove them before submitting.")
                    .foregroundStyle(.red)
            } else if photos.count >= Composer.maxPhotos {
                Text("Maximum of \(Composer.maxPhotos) photos per bulletin.")
            } else if !photos.isEmpty {
                let hasInvalid = photos.contains { !Composer.captionRange.contains($0.caption.count) }
                Text("At least \(Composer.captionRange.lowerBound) characters. \(Composer.captionRange.upperBound) max.")
                    .foregroundStyle(hasInvalid ? Color.red : Color.secondary)
            } else {
                EmptyView()
            }
        }) {
            addPhotosControl

            ForEach($photos) { photo in
                photoRow(photo: photo)
            }
        }
    }

    @ViewBuilder
    private var addPhotosControl: some View {
        let remaining = Composer.maxPhotos - photos.count
        PhotosPicker(
            selection: $pickerItems,
            maxSelectionCount: remaining,
            matching: .images,
            photoLibrary: .shared()
        ) {
            Label("Add photos", systemImage: "photo.on.rectangle.angled")
        }
        .onChange(of: pickerItems) { items in
            Task { await ingest(pickerItems: items) }
        }
        .disabled(photos.count >= Composer.maxPhotos)
    }

    private func photoRow(photo: Binding<DraftPhotoState>, onRemove: (() -> Void)? = nil, captionRequired: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let img = photo.wrappedValue.previewImage {
                    img
                        .resizable()
                        .scaledToFit()
                } else if let ref = photo.wrappedValue.reference, let url = URL(string: ref) {
                    // Edit-mode row: no local bytes, preview from the
                    // uploaded photo's reference URL.
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img): img.resizable().scaledToFit()
                        case .failure:
                            Rectangle().fill(Color(uiColor: .systemGroupedBackground))
                                .frame(height: 120)
                                .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                        case .empty:
                            Rectangle().fill(Color(uiColor: .systemGroupedBackground))
                                .frame(height: 120)
                                .overlay(ProgressView())
                        @unknown default:
                            EmptyView()
                        }
                    }
                } else {
                    Rectangle().fill(Color(uiColor: .systemGroupedBackground))
                        .frame(height: 120)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: 240)
            .background(Color(uiColor: .systemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                if photo.wrappedValue.isUploading {
                    ZStack {
                        Color.black.opacity(0.35)
                        ProgressView().tint(.white)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .overlay(alignment: .topTrailing) {
                Button {
                    if let onRemove { onRemove() } else { remove(photo.wrappedValue) }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.55))
                }
                .buttonStyle(.plain)
                .padding(6)
            }

            if let error = photo.wrappedValue.uploadError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if photo.wrappedValue.reference != nil {
                Label("Uploaded", systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.green)
            } else if photo.wrappedValue.isUploading {
                Label("Uploading…", systemImage: "arrow.up.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                // No reference, no error, no live upload — offline
                // pick that'll be sent by the submission queue.
                Label("Will upload when online", systemImage: "arrow.up.circle.badge.clock")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            captionEditor(photo: photo, captionRequired: captionRequired)
        }
    }

    /// Full-width caption field under each photo row. Uses TextField with
    /// axis:.vertical for native placeholder behavior (TextEditor has no
    /// built-in prompt), styled with the same rounded fill the feature-
    /// change comment editor uses so the composer's inline text inputs
    /// share a visual language.
    @ViewBuilder
    private func captionEditor(photo: Binding<DraftPhotoState>, captionRequired: Bool = true) -> some View {
        let count = photo.wrappedValue.caption.count
        // Feature photos accept an empty caption (counter stays neutral
        // while the user hasn't typed anything); bulletin photos still
        // require 8+ chars and flash the counter red below the floor.
        let valid: Bool = {
            if captionRequired { return Composer.captionRange.contains(count) }
            if count == 0 { return true }
            return count <= Composer.captionRange.upperBound
        }()
        let cappedBinding = Binding<String>(
            get: { photo.wrappedValue.caption },
            set: { photo.wrappedValue.caption = String($0.prefix(Composer.captionRange.upperBound)) }
        )
        VStack(alignment: .trailing, spacing: 4) {
            TextField(captionRequired ? "Caption" : "Caption (optional)", text: cappedBinding, axis: .vertical)
                .lineLimit(2...4)
                .font(.footnote)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            Text("\(count) / \(Composer.captionRange.upperBound)")
                .font(.caption2)
                .foregroundStyle(valid ? Color.secondary : Color.red)
        }
    }

    /// Allowed caption length. Mirrors the server's validation so we don't
    /// submit something it'll reject.
    // captionRange lives on `Composer` below — see comment above.

    @MainActor
    private func ingest(pickerItems items: [PhotosPickerItem]) async {
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            await ingest(photoData: data)
        }
        pickerItems = []
    }

    @MainActor
    private func ingest(photoData data: Data) async {
        guard photos.count < Composer.maxPhotos else { return }
        let photoId = UUID()
        // Persist bytes immediately so draft-save / offline Submit can
        // find them even if the app is killed mid-compose.
        draftStore.writePhoto(id: photoId, data: data)
        var draft = DraftPhotoState(id: photoId, data: data, caption: "")
        // Only attempt an eager upload when we actually have network —
        // otherwise skip and let the submission queue carry it up when
        // the user hits Submit.
        if submissionQueue.isNetworkAvailable {
            draft.isUploading = true
        }
        photos.append(draft)
        if submissionQueue.isNetworkAvailable {
            Task { await upload(draftId: photoId, data: data) }
        }
    }

    @MainActor
    private func upload(draftId: UUID, data: Data) async {
        do {
            let photo = try await BackroadStatus.shared.uploadDraftPhoto(data)
            if let idx = photos.firstIndex(where: { $0.id == draftId }) {
                photos[idx].reference = photo.reference
                photos[idx].uploadError = nil
                photos[idx].isUploading = false
            }
        } catch {
            BackroadStatusLog.composer.error("Eager upload for photo \(draftId, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            if let idx = photos.firstIndex(where: { $0.id == draftId }) {
                photos[idx].uploadError = error.localizedDescription
                photos[idx].isUploading = false
            }
        }
    }

    private func remove(_ photo: DraftPhotoState) {
        photos.removeAll { $0.id == photo.id }
        draftStore.removePhoto(id: photo.id)
    }

    /// Kicks off eager uploads for any photo that's sitting in
    /// `isPendingUpload` (picked offline, or a previous eager upload
    /// failed and we're trying again). Called on resume and whenever
    /// `isNetworkAvailable` flips true.
    @MainActor
    private func reuploadPendingPhotosIfOnline() {
        guard submissionQueue.isNetworkAvailable else { return }
        for idx in photos.indices where photos[idx].isPendingUpload || photos[idx].uploadError != nil {
            // Edit-mode rows carry no local bytes — nothing to retry.
            guard let data = photos[idx].data else { continue }
            photos[idx].isUploading = true
            photos[idx].uploadError = nil
            let id = photos[idx].id
            Task { await upload(draftId: id, data: data) }
        }
        // Feature photos go through the same eager-upload path; retry
        // any that are sitting with bytes + no reference.
        for (key, list) in featurePhotos {
            var mutated = list
            for i in mutated.indices where mutated[i].isPendingUpload || mutated[i].uploadError != nil {
                guard let data = mutated[i].data else { continue }
                mutated[i].isUploading = true
                mutated[i].uploadError = nil
                let id = mutated[i].id
                Task { await uploadFeaturePhoto(key: key, draftId: id, data: data) }
            }
            featurePhotos[key] = mutated
        }
    }

    @ViewBuilder
    private func roadLoadErrorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Text("Couldn't load road")
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    roadLoadError = nil
                    Task { await loadFullRoad() }
                } label: {
                    Label("Try again", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.red.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.red.opacity(0.25), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func submitErrorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text("Couldn't submit report")
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.red.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.red.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: Draft footer

    /// Footer section that surfaces when the composer is actively holding a
    /// draft for this road — lets the user blow their own work away or
    /// explicitly save-and-dismiss mid-composition.
    @ViewBuilder
    private var draftFooter: some View {
        if draftActive, draftStore.draft(forRoadId: roadId) != nil {
            groupedSection(footer: {
                Text("Your changes are saved automatically. Save and continue later to come back to this report, or discard it to throw it away.")
            }) {
                Button {
                    saveDraftAndDismiss()
                } label: {
                    Label("Save and continue later", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                Button(role: .destructive) {
                    discardDraft()
                    dismiss()
                } label: {
                    Label("Discard draft", systemImage: "trash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func discardDraft() {
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        draftStore.discard(id: draftId)
        draftStore.pruneOrphanPhotos()
    }

    /// Flushes any pending debounced save synchronously so the latest
    /// keystroke isn't lost, then dismisses. Tied to both the explicit
    /// "Save for later" button in the footer and the matching Cancel
    /// confirmation-dialog action.
    @MainActor
    private func saveDraftAndDismiss() {
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        if draftActive {
            draftStore.save(buildDraftSnapshot())
        }
        dismiss()
    }

    /// Cancel-button behaviour.
    ///
    /// Edit-of-pending-submission flow (`onRevert` non-nil): we treat
    /// Cancel as "put the queue entry back exactly as it was, discard
    /// any in-session edits, and dismiss." No dialog — the user chose to
    /// edit and chose to cancel; prompting would be noise. Only Submit
    /// actually updates the pending bulletin.
    ///
    /// Fresh-create flow: if there's in-progress content, prompt so the
    /// Save-for-later / Discard choice is visible. Otherwise just dismiss.
    @MainActor
    private func handleCancelTap() {
        if let onRevert {
            onRevert()
            discardDraft()
            dismiss()
            return
        }
        // Edit mode: in-session changes are memory-only. Dismiss with no
        // save-for-later prompt — the only commit path is Submit.
        if isEditing {
            dismiss()
            return
        }
        if hasInProgressWork {
            showCancelDialog = true
        } else {
            dismiss()
        }
    }

    private var hasInProgressWork: Bool {
        guard draftActive else { return false }
        if draftStore.draft(forRoadId: roadId) != nil { return true }
        return !description.isEmpty
            || !conditions.isEmpty
            || !createdFeatures.isEmpty
            || !photos.isEmpty
            || !vehicles.isEmpty
            || verifyMode
            || !featureStatuses.values.allSatisfy({ $0 == .unverified })
    }

    private var offlineBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
            Text("Offline — your work is saved locally.")
                .font(.footnote)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .foregroundStyle(.white)
        .background(Color.orange)
    }

    @ViewBuilder
    private var conditionsSection: some View {
        if !hasGeometry {
            if let error = roadLoadError {
                roadLoadErrorCard(error)
            } else {
                groupedSection {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading road…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            groupedSection("Road Conditions (Optional)", headerAccessory: {
                Button {
                    showConditionsInfo = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.footnote)
                }
                .accessibilityLabel("About road condition ratings")
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }, footer: {
                if verifyMode {
                    Text(roadConditions.isEmpty
                        ? "Current conditions aren't loaded — turn this off and pick conditions manually."
                        : "Drag the handles to mark where you drove. Current conditions will be applied to that range.")
                } else if !conditions.isEmpty {
                    Text("Drag handles where conditions changed.")
                } else {
                    EmptyView()
                }
            }) {
                // Dropdown is the primary call-to-action in the default flow.
                // Hidden once the user is in verify mode — the two paths are
                // mutually exclusive, and the toggle below is their way back.
                if !verifyMode {
                    conditionDropdown
                }

                // Only shown in the default empty state. Once the user has
                // picked a condition the dropdown's role is self-evident, and
                // in verify mode the toggle's label + footer explain the mode.
                if conditions.isEmpty && !verifyMode {
                    Text("Select multiple road conditions from the dropdown and drag condition handles to where conditions changed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                // The toggle is only meaningful before the user has started
                // marking individual condition changes — the two paths are
                // mutually exclusive. Once any condition is added, hide the
                // toggle; it reappears if the user clears them back out.
                if conditions.isEmpty {
                    Toggle("Conditions unchanged", isOn: $verifyMode)
                        .disabled(roadConditions.isEmpty)
                }

                if verifyMode {
                    verifySliderBody
                } else if !conditions.isEmpty {
                    conditionsEditor
                }
            }
        }
    }

    @ViewBuilder
    private var conditionDropdown: some View {
        Menu {
            ForEach(pickableConditions) { c in
                Button(c.displayName) { addCondition(c) }
            }
        } label: {
            HStack {
                Text(canAddMore ? "Add condition" : "Can't add more")
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
            }
            .foregroundStyle(canAddMore ? .primary : .secondary)
        }
        .disabled(!canAddMore)
    }

    @ViewBuilder
    private var conditionsEditor: some View {
        SegmentedSliderView(
            values: $sliderValues,
            range: 0...maxStepIndex,
            segmentColors: conditions.map(\.condition.uiColor),
            snap: Composer.snapStep,
            minimumGap: Composer.marginSteps,
            labels: sliderValues.map { formatStepDistance(Int($0)) }
        )
        .onChange(of: sliderValues) { new in
            syncFromSlider(new)
        }

        chipsRow
    }

    @ViewBuilder
    private var verifySliderBody: some View {
        SegmentedSliderView(
            values: $verifyValues,
            range: 0...maxStepIndex,
            segmentColors: [UIColor.systemBlue],
            snap: Composer.snapStep,
            minimumGap: Composer.marginSteps,
            labels: verifyValues.map { formatStepDistance(Int($0)) }
        )
    }

    private var chipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(conditions.enumerated()), id: \.element.id) { index, entry in
                    conditionChip(entry: entry, index: index)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: Vehicles

    private var pickableVehicles: [VehicleCategory] {
        VehicleCategory.userPickable.filter { !vehicles.contains($0) }
    }

    private var canAddVehicle: Bool {
        vehicles.count < Composer.maxVehicles && !pickableVehicles.isEmpty
    }

    @ViewBuilder
    private var vehiclesSection: some View {
        groupedSection("Modes of Travel", footer: {
            Text(vehicles.isEmpty
                 ? "Optional. Pick up to \(Composer.maxVehicles) modes you used on this road."
                 : "Up to \(Composer.maxVehicles). Tap × to remove.")
        }) {
            Menu {
                ForEach(pickableVehicles) { v in
                    Button(v.displayName) { addVehicle(v) }
                }
            } label: {
                HStack {
                    Text(canAddVehicle ? "Add mode" : "Can't add more")
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                }
                .foregroundStyle(canAddVehicle ? .primary : .secondary)
            }
            .disabled(!canAddVehicle)

            if !vehicles.isEmpty {
                vehicleChipsRow
            }
        }
    }

    private var vehicleChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(vehicles) { v in
                    vehicleChip(v)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func vehicleChip(_ v: VehicleCategory) -> some View {
        HStack(spacing: 6) {
            Text(v.displayName)
                .font(.footnote)
                .fontWeight(.medium)
            Button {
                vehicles.removeAll { $0 == v }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .fontWeight(.bold)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(.primary)
        .background(Color(uiColor: .secondarySystemFill))
        .clipShape(Capsule())
    }

    private func addVehicle(_ v: VehicleCategory) {
        guard canAddVehicle, !vehicles.contains(v) else { return }
        vehicles.append(v)
    }

    private func conditionChip(entry: ConditionEntry, index: Int) -> some View {
        HStack(spacing: 6) {
            Text(entry.condition.displayName)
                .font(.footnote)
                .fontWeight(.medium)
            Button {
                deleteCondition(at: index)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .fontWeight(.bold)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(entry.condition.chipForeground)
        .background(entry.condition.color)
        .clipShape(Capsule())
    }

    // MARK: State mutations

    private func addCondition(_ condition: Condition) {
        guard canAddMore else { return }
        // Picking a condition commits the user to the "changed" flow.
        // Leaves verifyMode cleanly so the verify slider doesn't linger if
        // they switched modes mid-flight via the dropdown.
        verifyMode = false
        let lastStep = conditions.last?.step ?? startStep
        let jump = max(Composer.marginSteps, (maxStepIndex * Composer.jumpFraction).rounded())
        let step = min(lastStep + jump, maxStepIndex)
        let entry = ConditionEntry(condition: condition, step: step)
        conditions.append(entry)
        rebuildSliderValues()
    }

    private func deleteCondition(at index: Int) {
        guard index >= 0 && index < conditions.count else { return }
        // Mirror the JS: if the deleted entry sits between two identical conditions,
        // merge them by removing both the prior and the deleted entry — but with the
        // no-duplicates rule we're enforcing, that merge case shouldn't fire. Keep
        // the branch anyway in case the server ever sends such data.
        if index > 0, index < conditions.count - 1,
           conditions[index - 1].condition == conditions[index + 1].condition {
            conditions.removeSubrange((index - 1)...index)
        } else {
            conditions.remove(at: index)
        }
        if conditions.isEmpty {
            startStep = 0
        }
        rebuildSliderValues()
    }

    private func rebuildSliderValues() {
        sliderValues = [startStep] + conditions.map(\.step)
    }

    private func syncFromSlider(_ newValues: [CGFloat]) {
        guard newValues.count == conditions.count + 1 else { return }
        startStep = newValues[0]
        var sorted = conditions
        for (i, v) in newValues.dropFirst().enumerated() where i < sorted.count {
            sorted[i].step = v
        }
        if sorted != conditions {
            conditions = sorted
        }
    }

    // MARK: Draft persistence

    /// Fingerprint used as the `.onChange` key — every value here is part of
    /// the draft, so when any of them differ we schedule a save. Keeping the
    /// whole thing Equatable in one place is cheaper than wiring a dozen
    /// separate `.onChange` modifiers.
    private struct DraftFingerprint: Equatable {
        let description: String
        let reportDate: Date
        let startStep: CGFloat
        let conditions: [ConditionEntry]
        let verifyMode: Bool
        let verifyValues: [CGFloat]
        let featureStatuses: [String: FeatureStatus]
        let featureChangeTypes: [String: String]
        let featureChangeComments: [String: String]
        let featureRemoved: [String: Bool]
        let createdFeatures: [CreatedFeature]
        let vehicles: [VehicleCategory]
        let photos: [DraftPhotoMeta]
        let featurePhotos: [String: [DraftPhotoMeta]]
        let roadName: String
    }

    private var draftFingerprint: DraftFingerprint {
        DraftFingerprint(
            description: description,
            reportDate: reportDate,
            startStep: startStep,
            conditions: conditions,
            verifyMode: verifyMode,
            verifyValues: verifyValues,
            featureStatuses: featureStatuses,
            featureChangeTypes: featureChangeTypes,
            featureChangeComments: featureChangeComments,
            featureRemoved: featureRemoved,
            createdFeatures: createdFeatures,
            vehicles: vehicles,
            photos: photoMetas,
            featurePhotos: featurePhotoMetas,
            roadName: roadName
        )
    }

    /// Current photos in the shape persisted to disk. Bytes aren't part of
    /// the fingerprint — writing them is a separate write that happens
    /// at pick time, not on every keystroke.
    private var photoMetas: [DraftPhotoMeta] {
        photos.map { DraftPhotoMeta(id: $0.id, caption: $0.caption, reference: $0.reference) }
    }

    /// Feature-photo metadata keyed by feature key. Same shape as
    /// `photoMetas` — the bytes live in the shared `DraftPhotos/` dir,
    /// so only the record needs to go into the draft JSON.
    private var featurePhotoMetas: [String: [DraftPhotoMeta]] {
        featurePhotos.mapValues { list in
            list.map { DraftPhotoMeta(id: $0.id, caption: $0.caption, reference: $0.reference) }
        }
    }

    private func buildDraftSnapshot() -> Draft {
        Draft(
            id: draftId,
            clientSubmissionId: clientSubmissionId,
            roadId: roadId,
            roadName: roadName.isEmpty ? nil : roadName,
            createdAt: draftCreatedAt,
            updatedAt: Date(),
            reportDate: reportDate,
            description: description,
            startStep: startStep,
            conditions: conditions,
            verifyMode: verifyMode,
            verifyValues: verifyValues,
            featureStatuses: featureStatuses,
            featureChangeTypes: featureChangeTypes,
            featureChangeComments: featureChangeComments,
            featureRemoved: featureRemoved,
            createdFeatures: createdFeatures,
            vehicles: vehicles,
            photos: photoMetas,
            featurePhotos: featurePhotoMetas,
            cachedRoad: cachedRoadDetail
        )
    }

    /// Called once on `.task`. If a stored draft matches this road, restore
    /// everything; otherwise this is a fresh composer and we claim a new
    /// draft slot that will start saving on first change. Drafts for other
    /// roads stay on disk untouched — they live in the Pending Bulletins
    /// list and are the user's to resume or discard independently.
    @MainActor
    private func loadDraftIfAny() {
        // Edit mode never touches the draft store: state is seeded from
        // the server bulletin and Submit writes back through
        // updateBulletin directly. Autosaving would silently persist
        // partial edits that bleed into a later create-flow open.
        if isEditing {
            seedFromEditingBulletin()
            return
        }
        if let draft = draftStore.draft(forRoadId: roadId) {
            applyDraft(draft)
        } else {
            draftActive = true
        }
        // Prune any photo bytes no live draft references (e.g. an app kill
        // between pick and save left orphan files, or a discard elsewhere
        // dropped a photo this slot never referenced).
        draftStore.pruneOrphanPhotos(extraKeep: Set(photos.map(\.id)))
    }

    /// Seeds composer state from the bulletin being edited. Geometry-free
    /// fields (description, date, vehicles, photos) land immediately;
    /// condition ratings depend on mapping each rating point back into a
    /// step index and get seeded once the road load completes — see
    /// `applyRoadDetail`.
    @MainActor
    private func seedFromEditingBulletin() {
        guard let b = editingBulletin else { return }
        description = b.comment
        reportDate = Date(timeIntervalSince1970: TimeInterval(b.bulletinDate) / 1000)
        vehicles = b.vehicles.compactMap { VehicleCategory(rawValue: $0.category) }
        photos = b.photos.map { p in
            DraftPhotoState(
                id: UUID(),
                data: nil,
                caption: p.caption,
                reference: p.reference,
                uploadError: nil,
                isUploading: false
            )
        }
        seedFeatureUpdatesFromBulletin(b.featureUpdates)
    }

    /// Translates the bulletin's `featureUpdates` back into the composer's
    /// per-feature state dictionaries so the user sees prior edits
    /// pre-selected. Submit then reserialises these via
    /// `buildFeatureUpdates()` — round-trip-safe for the three cases
    /// (created / removed / changed) the server tracks.
    @MainActor
    private func seedFeatureUpdatesFromBulletin(_ updates: [BulletinFeatureUpdate]) {
        for u in updates {
            // A bulletin can legally reference a feature that the server
            // has since removed from the live road (because this very
            // bulletin's `removed=true` was applied). Synthesize a
            // RoadFeatureDetail from the update so the row still appears
            // in the Removed state when the user edits.
            if u.removed, let fid = u.featureId,
               !discoveredFeatures.contains(where: { $0.id == fid }) {
                let synthesized = RoadFeatureDetail(
                    id: fid,
                    type: u.previousType,
                    displayName: u.previousType.replacingOccurrences(of: "_", with: " ").capitalized,
                    description: u.previousDescription,
                    position: u.position,
                    photos: []
                )
                discoveredFeatures.append(synthesized)
            }

            // Round-trip feature photos as already-uploaded rows (no local
            // bytes, reference only — same shape as edit-mode bulletin
            // photos). Removed updates intentionally drop their photos
            // since the server does too. Created-feature photos are
            // seeded under the featureId the server promoted them to.
            if let key = u.featureId, !u.removed, !u.photos.isEmpty {
                featurePhotos[key] = u.photos.map { photo in
                    DraftPhotoState(
                        id: UUID(),
                        data: nil,
                        caption: photo.caption,
                        reference: photo.reference,
                        uploadError: nil,
                        isUploading: false
                    )
                }
            }
            if u.created {
                // Rebuild the submission's "new feature" row verbatim
                // so the user sees their creation as a CreatedFeature
                // (with the New badge + inline comment + photos), not
                // as a verified-no-change discovered feature. Hide the
                // promoted live PathFeature from `discoveredFeatures`
                // so it doesn't double up.
                if let fid = u.featureId,
                   let creatable = CreatableFeatureType(rawValue: u.finalType) {
                    let created = CreatedFeature(
                        type: creatable,
                        position: u.position,
                        comment: u.comment?.isEmpty == false ? u.comment : nil,
                        promotedFeatureId: fid
                    )
                    createdFeatures.append(created)
                    editCreatedFeatureIds.insert(fid)
                    // Move any photos keyed by the live feature id into
                    // the created-feature's own key so the UI finds them.
                    if let moved = featurePhotos[fid] {
                        featurePhotos[created.id.uuidString] = moved
                        featurePhotos.removeValue(forKey: fid)
                    }
                } else if let fid = u.featureId {
                    // Type isn't user-creatable (shouldn't happen in
                    // practice — the Add Feature sheet only emits
                    // CreatableFeatureType values). Fall back to the
                    // old verified-row behavior so we don't lose it.
                    featureStatuses[fid] = .verified
                }
            } else if let fid = u.featureId {
                // Existing feature. Distinguish "actually changed" from
                // "verified" (the same shape `buildFeatureUpdates` emits
                // for a Verified row: removed=false, finalType==previousType,
                // no comment). Treating a verified row as Changed would
                // misreport the user's intent on the next Save.
                let hasComment = !(u.comment?.isEmpty ?? true)
                let typeChanged = u.finalType != u.previousType
                if u.removed || typeChanged || hasComment {
                    featureStatuses[fid] = .changed
                    if u.removed {
                        featureRemoved[fid] = true
                    } else if typeChanged {
                        featureChangeTypes[fid] = u.finalType
                    }
                    if hasComment, let c = u.comment {
                        featureChangeComments[fid] = c
                    }
                } else {
                    featureStatuses[fid] = .verified
                }
            }
            // `featureId == nil && created == false` means the targeted
            // feature was deleted server-side after the report. We can't
            // represent "edit a non-existent feature" in the composer —
            // dropping from the seed is fine; `buildFeatureUpdates` won't
            // re-emit them, so Save quietly cleans them up.
        }
    }

    /// Edit-mode-only: map each `BulletinConditionRating`'s `point` back
    /// to the nearest step index in `geometry.coordinates` and populate
    /// the slider state. Idempotent — only runs the first time geometry
    /// becomes available and the slider is still at defaults.
    @MainActor
    private func seedConditionsFromBulletinIfNeeded() {
        guard isEditing, conditions.isEmpty, startStep == 0,
              let b = editingBulletin, !b.conditionRatings.isEmpty, hasGeometry else { return }

        func nearestIndex(to point: [Double]) -> Int? {
            guard point.count >= 2 else { return nil }
            let lon = point[0]
            let lat = point[1]
            var bestIdx: Int?
            var bestDist = Double.infinity
            for (i, c) in geometry.coordinates.enumerated() where c.count >= 2 {
                let dx = c[0] - lon
                let dy = c[1] - lat
                let d = dx * dx + dy * dy
                if d < bestDist { bestDist = d; bestIdx = i }
            }
            return bestIdx
        }

        var ratings = b.conditionRatings
        // A leading UNKNOWN rating encodes "the user started past coord 0."
        // Lift it out into `startStep` so the slider renders it the same
        // way `buildConditionRatings` would serialize on submit.
        if let first = ratings.first, first.condition == Condition.unknown.rawValue,
           let idx = nearestIndex(to: first.point), idx > 0 {
            startStep = CGFloat(idx)
            ratings.removeFirst()
        }
        var newConditions: [ConditionEntry] = []
        for r in ratings {
            guard let cond = Condition(rawValue: r.condition),
                  let idx = nearestIndex(to: r.point) else { continue }
            newConditions.append(ConditionEntry(condition: cond, step: CGFloat(idx)))
        }
        conditions = newConditions
        sliderValues = [startStep] + newConditions.map(\.step)
    }

    /// Applies a draft that matches the current `roadId` into composer state.
    @MainActor
    private func applyDraft(_ draft: Draft) {
        draftId = draft.id
        draftCreatedAt = draft.createdAt
        clientSubmissionId = draft.clientSubmissionId
        if let name = draft.roadName { roadName = name }
        reportDate = draft.reportDate
        description = draft.description
        startStep = draft.startStep
        conditions = draft.conditions
        verifyMode = draft.verifyMode
        verifyValues = draft.verifyValues
        featureStatuses = draft.featureStatuses
        featureChangeTypes = draft.featureChangeTypes
        featureChangeComments = draft.featureChangeComments
        featureRemoved = draft.featureRemoved
        createdFeatures = draft.createdFeatures
        vehicles = draft.vehicles
        sliderValues = [startStep] + conditions.map(\.step)
        photos = draft.photos.compactMap { meta -> DraftPhotoState? in
            // Bytes gone from disk (user cleared app storage, etc.) → drop
            // the row rather than render a broken thumbnail.
            guard let data = draftStore.readPhoto(id: meta.id) else {
                BackroadStatusLog.composer.notice("Draft photo \(meta.id, privacy: .public) bytes missing on disk, dropping row")
                return nil
            }
            return DraftPhotoState(
                id: meta.id,
                data: data,
                caption: meta.caption,
                reference: meta.reference,
                uploadError: nil,
                isUploading: false
            )
        }
        featurePhotos = draft.featurePhotos.reduce(into: [String: [DraftPhotoState]]()) { acc, pair in
            let rows = pair.value.compactMap { meta -> DraftPhotoState? in
                guard let data = draftStore.readPhoto(id: meta.id) else {
                    BackroadStatusLog.composer.notice("Draft feature photo \(meta.id, privacy: .public) bytes missing on disk, dropping row")
                    return nil
                }
                return DraftPhotoState(
                    id: meta.id,
                    data: data,
                    caption: meta.caption,
                    reference: meta.reference,
                    uploadError: nil,
                    isUploading: false
                )
            }
            if !rows.isEmpty { acc[pair.key] = rows }
        }
        draftActive = true
        // Replay the cached road detail so the map / slider / features list
        // work immediately, before the live API fetch (which may fail offline).
        if let cached = draft.cachedRoad {
            applyRoadDetail(cached)
        }
        // Kick off eager uploads for any photos we skipped while offline —
        // the user may be online now (either immediately or shortly), and
        // getting these uploaded during composition means Submit lands
        // synchronously instead of being queued.
        reuploadPendingPhotosIfOnline()
    }

    private func clearDraftAfterSubmit() {
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        DraftStore.shared.discard(id: draftId)
        DraftStore.shared.pruneOrphanPhotos()
        draftActive = false
    }

    private func scheduleDraftSave() {
        guard draftActive else { return }
        // Edit flows (pending-submission via `onRevert`, published via
        // `isEditing`) don't persist to the draft store — only Submit
        // commits changes. Autosaving would silently persist partial
        // edits the user never confirmed.
        guard onRevert == nil, !isEditing else { return }
        pendingDraftSave?.cancel()
        let snapshot = buildDraftSnapshot()
        let work = DispatchWorkItem {
            DraftStore.shared.save(snapshot)
        }
        pendingDraftSave = work
        // 500ms debounce — covers typing bursts without hammering the disk.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: Submit

    @MainActor
    private func submit() async {
        busy = true
        errorMessage = nil
        defer { busy = false }

        if isEditing {
            await submitEdit()
            return
        }

        let ratings = verifyMode ? buildVerifiedConditionRatings() : buildConditionRatings()
        // Hand each photo to the queue with whatever we know about it:
        // the bytes are always present (create mode); a `reference` is
        // set iff the eager upload already succeeded. The queue uploads
        // any remaining bytes before calling createBulletin.
        var pendingPhotos: [PendingPhoto] = photos.compactMap { p in
            let caption = p.caption.trimmingCharacters(in: .whitespaces)
            guard !caption.isEmpty, let data = p.data else { return nil }
            return PendingPhoto(id: p.id, data: data, caption: caption, reference: p.reference)
        }
        // Feature-level photos join the same queue, each tagged with the
        // target feature's clientFeatureKey (discovered feature id or
        // created feature's UUID string). Feature photo captions are
        // optional, so we allow empty captions here.
        let featureUpdates = buildFeatureUpdates()
        for update in featureUpdates {
            guard let key = update.clientFeatureKey,
                  let rows = featurePhotos[key] else { continue }
            for row in rows {
                guard let data = row.data else { continue } // edit-mode re-uploads already have refs
                pendingPhotos.append(PendingPhoto(
                    id: row.id,
                    data: data,
                    caption: row.caption.trimmingCharacters(in: .whitespaces),
                    reference: row.reference,
                    featureKey: key
                ))
            }
        }
        let input = CreateBulletinInput(
            pathId: roadId,
            reportDate: reportDate,
            description: description,
            // Photos get filled in by the queue once every pendingPhoto
            // has a reference; keep this empty to avoid two sources of truth.
            photos: [],
            conditionRatings: ratings,
            vehicles: vehicles.map { VehicleInput(category: $0.rawValue) },
            featureUpdates: featureUpdates,
            clientSubmissionId: clientSubmissionId
        )

        // Snapshot the draft state into the queue entry so a failed /
        // queued submission can be edited from Pending Bulletins with
        // full composer fidelity (slider step indices, verifyMode, feature
        // statuses — things we can't recover from CreateBulletinInput alone).
        let snapshotData = try? JSONEncoder.iso8601.encode(buildDraftSnapshot())

        do {
            let outcome = try await SubmissionQueue.shared.submit(input, photos: pendingPhotos, roadName: roadName, draftSnapshot: snapshotData)
            switch outcome {
            case .completed(let bulletin):
                submittedId = bulletin.id
            case .queued(let pending):
                BackroadStatusLog.composer.notice("Submission queued (\(pending.id, privacy: .public); \(pending.pendingPhotoCount) photo(s) pending): \(pending.lastError ?? "unknown error", privacy: .public)")
                queuedMessage = "You're offline. We'll finish submitting as soon as you're back online."
            }
            // Either way the user has "sent" the report. The submission
            // queue owns the data now and shares our clientSubmissionId so
            // a later retry is still deduped on the server. Keeping the
            // draft around after this point would just resurrect their
            // typed content if they reopened the composer.
            clearDraftAfterSubmit()
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            onSubmit?()
            dismiss()
        } catch {
            BackroadStatusLog.composer.error("Submit failed non-retryable: \(error.localizedDescription, privacy: .public)")
            errorMessage = friendlySubmitError(error)
        }
    }

    /// Edit-mode submit: build the same `CreateBulletinInput` the create
    /// path uses and PUT it directly through the SDK. Bypasses the
    /// submission queue and draft cleanup — edits are online-only and
    /// the server enforces the 7-day edit window.
    @MainActor
    private func submitEdit() async {
        guard let bulletin = editingBulletin else { return }
        // A new photo still uploading can't be referenced in the PUT
        // body yet; wait for it (`canSubmit` already blocks, this is a
        // belt-and-suspenders guard for the race).
        if photos.contains(where: { $0.reference == nil && $0.data != nil }) {
            errorMessage = "A photo is still uploading. Wait for it to finish, then try again."
            return
        }
        let ratings = verifyMode ? buildVerifiedConditionRatings() : buildConditionRatings()
        let photoInputs: [PhotoInput] = photos.compactMap { p in
            let caption = p.caption.trimmingCharacters(in: .whitespaces)
            guard !caption.isEmpty, let reference = p.reference else { return nil }
            return PhotoInput(reference: reference, caption: caption)
        }
        // pathId is "create-only" per the API docs; CreateBulletinInput
        // requires it as a non-optional, so we pass the bulletin's
        // existing path — the server ignores it on PUT.
        // clientSubmissionId is likewise moot on PUT (no server-side
        // dedupe) but required by the struct, so pass a fresh UUID.
        let input = CreateBulletinInput(
            pathId: roadId,
            reportDate: reportDate,
            description: description,
            photos: photoInputs,
            conditionRatings: ratings,
            vehicles: vehicles.map { VehicleInput(category: $0.rawValue) },
            featureUpdates: buildFeatureUpdates(),
            clientSubmissionId: clientSubmissionId
        )
        do {
            _ = try await BackroadStatus.shared.updateBulletin(id: bulletin.id, input: input)
            submittedId = bulletin.id
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            onSubmit?()
            dismiss()
        } catch {
            BackroadStatusLog.composer.error("Edit submit failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = friendlySubmitError(error)
        }
    }

    /// Matches `getValues()` in condition-slider.js:
    ///   - If startStep > 0, prepend {point at startStep, condition: UNKNOWN}
    ///     (skipped if the user explicitly started with UNKNOWN — avoids
    ///     emitting two back-to-back UNKNOWN entries).
    ///   - Then append each condition entry in order.
    /// Handles are step indices into `geometry.coordinates`, so we look up
    /// the coord directly rather than translating meters.
    private func buildConditionRatings() -> [ConditionRatingInput] {
        guard hasGeometry, !conditions.isEmpty else { return [] }

        var ratings: [ConditionRatingInput] = []

        let firstIsUnknown = conditions.first?.condition == .unknown
        if startStep > 0, !firstIsUnknown, let startCoord = coord(atStep: Int(startStep)) {
            ratings.append(ConditionRatingInput(point: startCoord, condition: Condition.unknown.rawValue))
        }

        for entry in conditions {
            guard let coord = coord(atStep: Int(entry.step)) else { continue }
            ratings.append(ConditionRatingInput(point: coord, condition: entry.condition.rawValue))
        }

        return ratings
    }

    private func coord(atStep step: Int) -> [Double]? {
        guard step >= 0, step < geometry.coordinates.count else { return nil }
        return geometry.coordinates[step]
    }

    /// Verify mode: user has asserted "conditions on the map still apply to
    /// the stretch I drove." Produces the same conditionRatings the server
    /// would build in `PathBulletinService.createFromCurrentConditions`, but
    /// against the conditions we captured at API-fetch time. Doing this
    /// client-side means an offline submission later still reflects what the
    /// user saw, not whatever the server has moved on to.
    ///
    /// Algorithm — keep in sync with the Kotlin original:
    ///   1. If the user started past coord 0, prepend UNKNOWN at verifyFromPoint
    ///   2. Walk roadConditions in coord order. For each condition:
    ///      - Include it verbatim if its index is in [fromIdx, atIdx]
    ///      - Otherwise, if verifyAtPoint falls strictly between the last
    ///        included condition's index and this one, emit this condition's
    ///        value at verifyAtPoint (conditions apply backwards, so an
    ///        end-point between two change points inherits the later one)
    private func buildVerifiedConditionRatings() -> [ConditionRatingInput] {
        guard hasGeometry, verifyValues.count == 2, !roadConditions.isEmpty else { return [] }
        let fromIdx = Int(verifyValues[0])
        let atIdx = Int(verifyValues[1])
        guard fromIdx >= 0, atIdx >= fromIdx, atIdx < geometry.coordinates.count else { return [] }

        let verifyFromPoint = geometry.coordinates[fromIdx]
        let verifyAtPoint = geometry.coordinates[atIdx]

        var ratings: [ConditionRatingInput] = []

        if fromIdx > 0 {
            ratings.append(ConditionRatingInput(point: verifyFromPoint, condition: Condition.unknown.rawValue))
        }

        var lastConditionPointIndex = 0
        for cp in roadConditions {
            guard let cpIdx = geometry.coordinates.firstIndex(where: { $0 == cp.point }) else { continue }

            if cpIdx >= fromIdx, cpIdx <= atIdx {
                lastConditionPointIndex = cpIdx
                ratings.append(ConditionRatingInput(point: cp.point, condition: cp.condition))
            }

            if atIdx > lastConditionPointIndex, atIdx < cpIdx {
                ratings.append(ConditionRatingInput(point: verifyAtPoint, condition: cp.condition))
                lastConditionPointIndex = cpIdx
            }
        }

        // /bulletins' validator (`PathService.isValidConditionUpdate`) rejects
        // adjacent-equal conditions. The server-side verify path avoids this
        // by going straight to deduplicateConditionRatings — we don't have
        // that affordance here, so collapse any neighbors ourselves before
        // submit. Happens most often when the road has no real pathConditions
        // and we've emitted both a start-UNKNOWN and an end-UNKNOWN from the
        // synthetic trailing segment.
        return dedupeAdjacentRatings(ratings)
    }

    private func dedupeAdjacentRatings(_ ratings: [ConditionRatingInput]) -> [ConditionRatingInput] {
        var result: [ConditionRatingInput] = []
        for r in ratings where result.last?.condition != r.condition {
            result.append(r)
        }
        return result
    }

    /// Emits a FeatureUpdateInput for each feature the user explicitly acted on
    /// (verified or removed) plus every new feature placed via "Add Feature".
    /// Features left at .unverified are not touched — the server treats absent
    /// entries as "no comment."
    private func buildFeatureUpdates() -> [FeatureUpdateInput] {
        var updates: [FeatureUpdateInput] = discoveredFeatures.compactMap { feature in
            // Managed features are owned by the server — never emit updates
            // for them, even if a stale draft carried a non-unverified status.
            if FeatureIcon.isManaged(feature.type) { return nil }
            let status = featureStatuses[feature.id] ?? .unverified
            let featurePhotoInputs = photoInputs(forFeatureKey: feature.id)
            let hasFeaturePhotos = !featurePhotoInputs.isEmpty
                || featurePhotos[feature.id]?.isEmpty == false
            // If the user attached photos while the dropdown was still
            // Didn't See, promote to No Change so the submission actually
            // carries the photos (an unverified entry is dropped below).
            let effectiveStatus: FeatureStatus = {
                if status == .unverified && hasFeaturePhotos { return .verified }
                return status
            }()
            switch effectiveStatus {
            case .unverified:
                return nil
            case .verified:
                return FeatureUpdateInput(
                    featureId: feature.id,
                    finalType: feature.type,
                    removed: false,
                    created: false,
                    photos: featurePhotoInputs.isEmpty ? nil : featurePhotoInputs,
                    clientFeatureKey: feature.id
                )
            case .changed:
                // If the type has no transition options (impasse, warning, …),
                // keep the original type and let the comment carry the update.
                let finalType = FeatureTransition.options(for: feature.type) != nil
                    ? (featureChangeTypes[feature.id] ?? feature.type)
                    : feature.type
                let trimmed = (featureChangeComments[feature.id] ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let removed = featureRemoved[feature.id] ?? false
                return FeatureUpdateInput(
                    featureId: feature.id,
                    finalType: finalType,
                    comment: trimmed.isEmpty ? nil : trimmed,
                    removed: removed,
                    created: false,
                    // Server drops photos on removed updates — skip the
                    // payload entirely rather than send bytes it ignores.
                    photos: (removed || featurePhotoInputs.isEmpty) ? nil : featurePhotoInputs,
                    clientFeatureKey: removed ? nil : feature.id
                )
            }
        }
        updates.append(contentsOf: createdFeatures.map { feature in
            let createdPhotos = photoInputs(forFeatureKey: feature.id.uuidString)
            // Edit-mode rehydrations of a previously-created feature
            // already exist on the server. Emit them as existing-feature
            // updates (created=false, featureId=live id, position omitted)
            // so the server doesn't trip the "feature already exists"
            // guard. Fresh-create rows stay created=true.
            if let liveId = feature.promotedFeatureId {
                return FeatureUpdateInput(
                    featureId: liveId,
                    finalType: feature.type.rawValue,
                    comment: feature.comment,
                    removed: false,
                    created: false,
                    position: nil,
                    photos: createdPhotos.isEmpty ? nil : createdPhotos,
                    clientFeatureKey: feature.id.uuidString
                )
            }
            return FeatureUpdateInput(
                featureId: nil,
                finalType: feature.type.rawValue,
                comment: feature.comment,
                removed: false,
                created: true,
                position: feature.position,
                photos: createdPhotos.isEmpty ? nil : createdPhotos,
                clientFeatureKey: feature.id.uuidString
            )
        })
        return updates
    }

    /// PhotoInput[] for a given feature key, dropping rows that are still
    /// pending upload (no reference yet). Callers upstream gate Submit on
    /// `allFeaturePhotosReferenced` so this shouldn't silently drop
    /// anything the user intends to submit.
    private func photoInputs(forFeatureKey key: String) -> [PhotoInput] {
        (featurePhotos[key] ?? []).compactMap { photo in
            guard let ref = photo.reference else { return nil }
            let caption = photo.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            return PhotoInput(reference: ref, caption: caption)
        }
    }

    /// True when every feature photo the composer is holding has made it
    /// up to the server. Blocks Submit while any eager upload is still in
    /// flight or has failed (reference missing but data present).
    private var allFeaturePhotosReferenced: Bool {
        for (_, list) in featurePhotos {
            for photo in list where photo.reference == nil && photo.data != nil {
                return false
            }
        }
        return true
    }

    // MARK: Helpers

    private func formatDistance(_ meters: Double) -> String {
        if meters < 1000 {
            return "\(Int(meters.rounded())) m"
        }
        return String(format: "%.1f km", meters / 1000)
    }

    /// Formats a step index as distance-from-start using the cumulative
    /// haversine distances we precomputed on `geometry`.
    private func formatStepDistance(_ step: Int) -> String {
        guard step >= 0, step < geometry.cumulativeDistances.count else { return "0" }
        return formatDistance(geometry.cumulativeDistances[step])
    }

    /// Distance-from-start label for a feature's position. Matches the web
    /// composer's "@ 1.2 km" display format. Returns nil if geometry hasn't
    /// loaded yet or the feature's coord isn't in the path.
    private func featureDistanceLabel(position: [Double]) -> String? {
        guard position.count >= 2, hasGeometry else { return nil }
        guard let idx = geometry.coordinates.firstIndex(where: { $0 == position }),
              idx < geometry.cumulativeDistances.count else { return nil }
        let km = geometry.cumulativeDistances[idx] / 1000
        return String(format: "@ %.1f km", km)
    }

    /// Replicates the insetGrouped Form section visual in a plain VStack so
    /// the map above us can bleed to the screen edges while the rest of the
    /// composer keeps the familiar iOS grouped-form look. Uppercase header
    /// tab, rounded-rect body, optional small-type footer — same spacing
    /// Apple uses in Settings.
    @ViewBuilder
    private func groupedSection<Content: View, Footer: View, HeaderAccessory: View>(
        _ header: String? = nil,
        @ViewBuilder headerAccessory: () -> HeaderAccessory,
        @ViewBuilder footer: () -> Footer,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let header {
                HStack(spacing: 6) {
                    Text(header.uppercased())
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    headerAccessory()
                    Spacer(minLength: 0)
                }
                .padding(.leading, 16)
                .padding(.trailing, 16)
            }
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 10)
            )
            footer()
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private func groupedSection<Content: View, Footer: View>(
        _ header: String? = nil,
        @ViewBuilder footer: () -> Footer,
        @ViewBuilder content: () -> Content
    ) -> some View {
        groupedSection(header, headerAccessory: { EmptyView() }, footer: footer, content: content)
    }

    @ViewBuilder
    private func groupedSection<Content: View>(
        _ header: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        groupedSection(header, headerAccessory: { EmptyView() }, footer: { EmptyView() }, content: content)
    }

    /// Multi-line comment editor used by the "Changed" feature flow. Styled
    /// as a rounded fill (matches how comment fields look elsewhere in iOS
    /// Settings-style forms) with a lightweight placeholder overlay since
    /// TextEditor has no built-in prompt.
    @ViewBuilder
    private func commentEditor(for featureId: String, placeholder: String? = nil) -> some View {
        let binding = Binding<String>(
            get: { featureChangeComments[featureId] ?? "" },
            set: { featureChangeComments[featureId] = String($0.prefix(200)) }
        )
        let prompt = (placeholder?.isEmpty == false) ? placeholder! : "Comment (optional)"
        ZStack(alignment: .topLeading) {
            TextEditor(text: binding)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 84) // ~3 lines of .footnote + padding
                .font(.footnote)
            if binding.wrappedValue.isEmpty {
                Text(prompt)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 14)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
    }

    /// Shared title line for feature rows: bold name, optional "@ X.X km"
    /// distance tag, and an optional badge (e.g. "New" for created features).
    @ViewBuilder
    private func featureTitleLine(name: String, position: [Double], badge: String? = nil, badgeColor: Color = .accentColor, strikethrough: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(name)
                .font(.callout)
                .fontWeight(.semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .strikethrough(strikethrough, color: .secondary)
                .foregroundStyle(strikethrough ? Color.secondary : Color.primary)
            if let distance = featureDistanceLabel(position: position) {
                Text(distance)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .strikethrough(strikethrough, color: .secondary)
            }
            if let badge {
                Text(badge)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(badgeColor)
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
    }
}

struct ConditionEntry: Identifiable, Equatable, Codable {
    let id: UUID
    var condition: Condition
    /// Step index into `geometry.coordinates`. Matches `condition-slider.js`.
    var step: CGFloat

    init(id: UUID = UUID(), condition: Condition, step: CGFloat) {
        self.id = id
        self.condition = condition
        self.step = step
    }
}

struct DraftPhotoState: Identifiable {
    let id: UUID
    /// Local image bytes. Nil for photos seeded from an existing bulletin
    /// (edit mode) — those render from `reference` via AsyncImage and
    /// never need re-upload. Create-mode rows always carry bytes.
    let data: Data?
    var caption: String
    var reference: String?
    var uploadError: String?
    /// True while an upload Task is live. Explicit rather than derived
    /// from (reference == nil && uploadError == nil) because an
    /// offline-captured photo sits in that "neither succeeded nor failed"
    /// state without an upload actually being in flight — the submission
    /// queue will pick it up on Submit.
    var isUploading: Bool

    init(id: UUID = UUID(), data: Data?, caption: String, reference: String? = nil, uploadError: String? = nil, isUploading: Bool = false) {
        self.id = id
        self.data = data
        self.caption = caption
        self.reference = reference
        self.uploadError = uploadError
        self.isUploading = isUploading
    }

    /// Photo has no server reference yet AND we aren't actively uploading
    /// — it's waiting for the submission queue (or a retry of a failed
    /// eager upload) to carry it the rest of the way. Edit-mode rows
    /// (reference present, no local bytes) are never pending.
    var isPendingUpload: Bool {
        data != nil && reference == nil && uploadError == nil && !isUploading
    }

    /// SwiftUI `Image` for preview when local bytes are present. Nil for
    /// edit-mode rows or when bytes can't be decoded — the caller falls
    /// back to AsyncImage against `reference`.
    var previewImage: Image? {
        guard let data, let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
    }
}

/// Non-generic companion holding the composer's tunable constants. Lives
/// outside `ReportComposerView` because Swift forbids static stored
/// properties on generic types and the composer took on a `<Map: View>`
/// parameter when we abstracted the map backend.
enum Composer {
    static let submitErrorAnchorId = "submit-error-card"
    static let maxConditions = 5
    static let snapStep: CGFloat = 1
    static let marginSteps: CGFloat = 2
    static let jumpFraction: CGFloat = 0.10
    static let maxPhotos = 8
    static let maxFeaturePhotos = 3
    static let maxVehicles = 3
    static let captionRange = 8...200
}
