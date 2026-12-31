//
//  SlideShowViewModel.swift
//  immichSlides
//
//  Created by sudoHG on 2026/1/25.
//

import Foundation
import Combine
import CryptoKit
import CoreGraphics
import OSLog

enum SmartFillMainActorPlannerCallSite: String, CaseIterable, Sendable {
    case initialPlanning
    case manualNext
    case autoplayNext
    case requestScene
    case displayModeProtectionRebuild
    case initialSmartFillRebuild
}

@MainActor
class SlideShowViewModel: ObservableObject {
    private static let maximumPlaybackPoolAssetCount: Int = 200
    private static let autoplayRenderWindowRadius: Int = 1
    private static let manualRenderWindowRadius: Int = 2
    private static let diagnosticHistoryLookbackCount: Int = 8

    struct SmartFillScenePlan {
        let scene: PlaybackScene
        let nextCandidateCursorOffset: Int
        let displayedAssetIds: Set<String>
    }

    @Published private(set) var assets: [Asset] = []
    // The current display position is only read back from the engine; views cannot change playback facts directly.
    @Published private(set) var currentIndex: Int = 0
    // The target position is an adapter readout of the pending transition.
    @Published private(set) var targetIndex: Int = 0
    // The slide-change trigger uses the transition identity, so a reused numeric index does not hide a new scene.
    @Published private(set) var targetTransitionToken: UUID = UUID()

    @Published private(set) var isLoading: Bool = true

    @Published private(set) var isLoadingMore: Bool = false

    @Published private(set) var emptyPlaybackMessage: String? = nil

    // didSet does not run during init; any init-time assignment must also initialize the loader with that capacity.
    @Published var maxAssetCount: Int = SlideShowViewModel.maximumPlaybackPoolAssetCount {
        didSet { poolLoader.updateMaximumAssetCount(maxAssetCount) }
    }

    @Published var isAutoPlay: Bool = true

    @Published var autoPlayInterval: Double = PlaybackIntervalPolicy.minimumInterval

    var source: PlaybackSource { poolLoader.currentSource }
    let playbackSettingsStore: PlaybackSettingsStore
    private var playbackSettingsChangeObserver: NSObjectProtocol?
    private var serverConfigurationChangeObserver: NSObjectProtocol?
    private var refillTask: (id: UUID, task: Task<Void, Never>)?
    private var faceBoxTopUpTask: Task<Void, Never>?

    // The facade and loader share this file so no external caller can apply raw projection updates.
    private let poolLoader: PlaybackPoolLoader

    private struct PlaybackLoadIdentity {
        fileprivate let value: PlaybackPoolLoader.InitialLoadIdentity
    }

    private var appliedInitialLoadIdentity: PlaybackLoadIdentity? {
        poolLoader.appliedInitialLoadIdentity.map { PlaybackLoadIdentity(value: $0) }
    }

    let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "immichSlides",
        category: "Playback"
    )
    #if DEBUG
    private let qaPlaybackSequenceLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "immichSlides",
        category: "QAPlaybackSequence"
    )
    #endif
    let playbackSession = PlaybackSessionOwner()
    let candidateProgression = PlaybackCandidateProgression()
    private(set) var playbackDisplayMode: PlaybackDisplayMode = .smartFill
    let runtimeEvidenceRecorder = PlaybackRuntimeEvidenceRecorder()
    var smartFillSurface: PlaybackSmartFillSurface? { candidateProgression.surface }
    var smartFillProtectionSnapshot: PlaybackProtectionSnapshot { candidateProgression.protectionSnapshot }
    let scenePresentationEffectExecutor = ScenePresentationEffectExecutor()
    private(set) lazy var scenePresentationWakeUpScheduler = ScenePresentationWakeUpScheduler(
        // If the facade is gone, delivery discards this fallback clock value.
        now: { [weak self] in self?.scenePresentationTimestamp() ?? ProcessInfo.processInfo.systemUptime },
        deliver: { [weak self] event, timestamp in
            guard let self else { return }
            self.executeScenePresentationEffects(
                self.playbackSession.reduceScenePresentation(event, at: timestamp)
            )
        }
    )
    private(set) var pendingAutomaticScenePlanningRequest: ScenePresentationPlanningRequest?
    @Published private(set) var scenePresentationRevision = UUID()
    #if DEBUG
    var automaticFadeMidpointPauseTask: Task<Void, Never>?
    var automaticFadeMidpointPauseDeadlineForTesting: TimeInterval?
    var didReceiveFirstUserPlayForTesting = false
    var didPauseAtAutomaticFadeMidpointForTesting = false
    var didPauseOnInitialStableSceneForTesting = false
    private(set) var smartFillCandidateSummaryBuildCountForTestingStorage: Int = 0
    private(set) var smartFillMainActorPlannerCallCountsForTesting: [SmartFillMainActorPlannerCallSite: Int] = [:]
    #endif
    #if DEBUG
    var qaPlaybackSequenceEvidenceEnabledForTesting: Bool = false
    var qaPlaybackSequenceOSLogEmitterForTesting: ((String) -> Void)? = nil
    #endif

    var renderCount: Int {  // Autoplay window: 1 on each side; manual: 2 on each side.
        isAutoPlay ? Self.autoplayRenderWindowRadius : Self.manualRenderWindowRadius
    }
    var playbackScenes: [PlaybackScene] {
        playbackSession.scenes
    }
    #if DEBUG
    var retainedPlaybackHistoryRecipesForTesting: [PlaybackScene] { playbackSession.retainedHistoryRecipesForTesting }

    var smartFillCandidateCursorIndexForTesting: Int {
        candidateProgression.currentCursorIndex
    }

    var pendingPlaybackHistoryLedgerCommitCountForTesting: Int {
        playbackSession.pendingHistoryCommitCountForTesting
    }

    var activeScenePresentationBarrierForTesting: ScenePresentationLayerIdentity? {
        scenePresentationEffectExecutor.activeBarrierForTesting
    }

    /// Counts prerender barrier attempts, so tests can tell a kept barrier from a restarted one.
    var scenePresentationBarrierAttemptCountForTesting: Int {
        scenePresentationEffectExecutor.barrierAttemptCountForTesting
    }

    var pendingSmartFillCursorResumeAfterLoadMoreAssetCountForTesting: Int? {
        candidateProgression.pendingResumeAssetCountForTesting
    }

    func markCurrentSmartFillPoolConsumedForTesting(candidateCursorIndex: Int = 0) {
        candidateProgression.markPoolConsumedForTesting(assets: assets, candidateCursorIndex: candidateCursorIndex)
    }
    #endif
    func scene(at index: Int) -> PlaybackScene? {
        playbackSession.scene(at: index)
    }
    var safeCurrentScene: PlaybackScene? {
        scene(at: currentIndex)
    }
    var canRequestPreviousScene: Bool {
        playbackSession.canRequestPreviousScene
    }
    var sceneRenderSnapshot: PlaybackSessionEngine.SceneRenderSnapshot {
        playbackSession.sceneRenderSnapshot(at: scenePresentationTimestamp())
    }
    func scene(
        for layer: PlaybackSessionEngine.SceneRenderLayer
    ) -> PlaybackScene? {
        playbackSession.scene(for: layer.identity)
    }
    func scenePresentationLayerIdentity(
        for layer: PlaybackSessionEngine.SceneRenderLayer
    ) -> ScenePresentationLayerIdentity {
        ScenePresentationLayerIdentity(
            generation: layer.identity.generation,
            sceneID: layer.identity.sceneID,
            layerID: "scene-root"
        )
    }
    func isScenePresentationBarrierComplete(
        for layer: PlaybackSessionEngine.SceneRenderLayer
    ) -> Bool {
        scenePresentationEffectExecutor.isBarrierComplete(for: scenePresentationLayerIdentity(for: layer))
    }

    /// Pass only the active barrier's attempt to its renderer; other layers' callbacks cannot advance this barrier.
    func scenePresentationRendererAttemptID(
        for layer: PlaybackSessionEngine.SceneRenderLayer
    ) -> UUID? {
        scenePresentationEffectExecutor.rendererAttemptID(for: scenePresentationLayerIdentity(for: layer))
    }
    var isSmartFillPresentationModeActive: Bool {
        playbackDisplayMode == .smartFill && !PlatformCompat.shouldForceSinglePhotoPlaybackForTesting
    }
    func updateSmartFillMotionReduceMotionEnabled(_ isEnabled: Bool) {
        executeScenePresentationEffects(
            playbackSession.reduceScenePresentation(
                .reduceMotionChanged(isEnabled),
                at: scenePresentationTimestamp()
            )
        )
        publishScenePresentationChange()
    }
    /// Motion is planned to stay coverage-safe only within the scene's longest visible window. A photo held longer,
    /// while a manual target is still loading, rests at the end of that motion instead of extrapolating past it.
    nonisolated static func renderedMotionActiveTime(
        of layer: PlaybackSessionEngine.SceneRenderLayer,
        lifecycle: SceneLifecycleContract
    ) -> TimeInterval {
        min(layer.motionActiveTime, lifecycle.longestVisibleMotionDuration)
    }

    func motionRuntimeContext(
        for layer: PlaybackSessionEngine.SceneRenderLayer,
        platform: MotionPlatform,
        isReduceMotionEnabled: Bool
    ) -> MotionRuntimeContext? {
        guard let scene = playbackSession.scene(for: layer.identity),
            let target = playbackSession.presentationTarget(for: layer.identity)
        else {
            return nil
        }
        let renderRole = MotionRenderRole(scenePresentationLayerRole: layer.role)
        let eligibility = motionEligibility(
            scene: scene,
            renderRole: renderRole,
            platform: platform,
            isReduceMotionEnabled: isReduceMotionEnabled
        )
        let isSinglePhoto =
            playbackDisplayMode == .singlePhoto || PlatformCompat.shouldForceSinglePhotoPlaybackForTesting
        let canRenderFrozenTransform =
            isReduceMotionEnabled && layer.isMotionEnabled
            && (isSinglePhoto
                || motionEligibility(
                    scene: scene,
                    renderRole: renderRole,
                    platform: platform,
                    isReduceMotionEnabled: false
                ).isTransformEnabled)
        return MotionRuntimeContext(
            sceneId: scene.id,
            renderRole: renderRole,
            lifecycle: target.lifecycle,
            motionActiveTime: Self.renderedMotionActiveTime(of: layer, lifecycle: target.lifecycle),
            isMotionEnabled: layer.isMotionEnabled
                && (isSinglePhoto || eligibility.isTransformEnabled || canRenderFrozenTransform),
            isReduceMotionEnabled: isReduceMotionEnabled
        )
    }
    #if DEBUG
    var smartFillMotionProbeDebugFieldsForTesting: [String: String] {
        var fields: [String: String] = [:]
        if let targetIndex = playbackSession.preparedNext?.targetIndex {
            fields["preparedNextTargetIndex"] = String(targetIndex)
        } else {
            fields["preparedNextTargetIndex"] = "none"
        }
        if let sourceCursor = playbackSession.preparedNext?.cursorEffect?.sourceCursor {
            fields["preparedNextSourceCursor"] = String(sourceCursor)
        } else {
            fields["preparedNextSourceCursor"] = "none"
        }
        if let currentSourceCursor = currentPreparedSmartFillSourceCursor() {
            fields["currentPreparedSourceCursor"] = String(currentSourceCursor)
        } else {
            fields["currentPreparedSourceCursor"] = "none"
        }
        if let lookaheadSourceCursor = candidateProgression.lookaheadDiagnosticSnapshotForTesting?.sourceCursor {
            fields["lookaheadCachedSourceCursor"] = String(lookaheadSourceCursor)
        } else {
            fields["lookaheadCachedSourceCursor"] = "none"
        }
        if let selectedCount = candidateProgression.lookaheadDiagnosticSnapshotForTesting?.selectedCount {
            fields["lookaheadCachedSelectedCount"] = String(selectedCount)
        } else {
            fields["lookaheadCachedSelectedCount"] = "none"
        }
        return fields
    }

    #endif
    var visibleImageAssetId: String? {
        sceneRenderSnapshot.layers
            .last { layer in
                layer.opacity > 0 && (layer.role == .incoming || layer.role == .stable)
            }?
            .identity
            .assetID
    }
    #if DEBUG
    var visibleImageAssetIdProbeLabel: String {
        visibleImageAssetId ?? "no-asset"
    }
    #endif
    var visibleOverlayState: PlaybackVisibleOverlayState? {
        guard let visibleScene = playbackSession.currentScene else { return nil }
        return PlaybackVisibleOverlayState(
            ownerSceneId: visibleScene.id,
            ownerPrimaryAssetId: visibleScene.primaryAssetId
        )
    }
    #if DEBUG
    @Published private(set) var playbackImageCachePersistenceSnapshot = PlaybackImageCachePersistenceSnapshot(
        checkSequence: 0,
        activeTaskCount: 0,
        readyFullsizeCount: 0,
        diskReadyFullsizeCount: 0,
        readyPreviewCount: 0,
        diskReadyPreviewCount: 0
    )
    private var playbackImageCachePersistenceCheckSequence = 0

    var playbackImageRequestLifecycleSummaryJSON: String {
        let summary = downloadManager.playbackImageRequestLifecycleSummary()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(summary),
            let json = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return json
    }

    func flushPlaybackImageRequestLifecycleEvidenceForDiagnostics() {
        downloadManager.flushPlaybackImageRequestLifecycleEvidenceForDiagnostics()
    }

    var playbackImageCachePersistenceSnapshotJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(playbackImageCachePersistenceSnapshot),
            let json = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return json
    }

    func checkPlaybackImageCachePersistenceForDiagnostics() {
        playbackImageCachePersistenceCheckSequence += 1
        let checkSequence = playbackImageCachePersistenceCheckSequence
        Task { [weak self] in
            guard let self else { return }
            let snapshot = await self.downloadManager.playbackImageCachePersistenceSnapshotForDiagnostics(
                checkSequence: checkSequence
            )
            guard checkSequence == self.playbackImageCachePersistenceCheckSequence else { return }
            self.playbackImageCachePersistenceSnapshot = snapshot
        }
    }

    var playbackHistoryLedgerDiagnosticsSummaryJSON: String {
        let history = playbackSession.historySnapshot(lookbackCount: Self.diagnosticHistoryLookbackCount)
        let object: [String: Any] = [
            "schemaVersion": "playback-history-ledger-diagnostics-v1",
            "entryCount": history.entryCount,
            "cursor": history.cursor.map { $0 as Any } ?? NSNull(),
            "canPrevious": history.canPrevious,
            "canRedo": history.canRedo,
            "currentPrimaryAssetId": history.currentPrimaryAssetID ?? "nil",
            "suffixPrimaryAssetIds": history.suffixPrimaryAssetIDs
        ]
        guard JSONSerialization.isValidJSONObject(object),
            let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            let json = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return json
    }
    #endif
    var visibleOverlayScene: PlaybackScene? {
        visibleOverlayScene(in: sceneRenderSnapshot)
    }
    func visibleOverlayScene(
        in snapshot: PlaybackSessionEngine.SceneRenderSnapshot
    ) -> PlaybackScene? {
        // Pick the EXIF owner by each rendered layer's actual contribution; visibleOverlayState still manages the
        // playback pool anchor.
        let backToFront =
            snapshot.layers.filter { $0.role == .outgoing } + snapshot.layers.filter { $0.role != .outgoing }
        var transmission = 1.0
        var greatestWeight = 0.0
        var owner: PlaybackSessionEngine.SceneRenderLayer?
        for layer in backToFront.reversed() {
            let weight = layer.opacity * transmission
            if weight > 0, weight >= greatestWeight {
                owner = layer
                greatestWeight = weight
            }
            transmission *= 1 - layer.opacity
        }
        guard let owner = owner ?? backToFront.last(where: { $0.role == .outgoing }) else {
            return nil
        }
        return scene(for: owner)
    }
    var visibleOverlayAsset: Asset? {
        visibleOverlayScene?.primaryAsset
    }
    #if DEBUG
    var overlayAssetIdProbeLabel: String {
        guard let overlayState = visibleOverlayState else { return "no-overlay" }
        return overlayState.ownerPrimaryAssetId ?? "no-asset"
    }
    #endif

    var safeCurrentAsset: Asset? {
        safeCurrentScene?.primaryAsset
    }

    var preloadCount: Int {
        isAutoPlay ? 3 : 5  // Manual navigation may move faster, so preload more.
    }

    let downloadManager: AssetsDownloadManager = AssetsDownloadManager.shared
    // In soloOnly, refill the pool when <= 8 remain instead of waiting for the last 20%; Vision re-checks are slower.

    let soloOnlyLoadMoreRemainingTriggerCount: Int = 8
    let smartFillCandidateWindowCount: Int = 36

    @Published private(set) var autoPlayRecoveryMessage: String? = nil
    #if DEBUG
    var smartFillMotionPreparedSlotPreloadHookForTesting: (([String]) -> Void)? = nil
    #endif
    var playbackSourceGeneration: Int { poolLoader.sourceGeneration }

    @Published private(set) var didFirstPreload: Bool = false
    #if DEBUG
    // Tests can replace the first pool load to simulate a cold-start race where an old task returns late.

    var loadAssetsHookForTesting: ((PlaybackSource) async throws -> [Asset])? {
        get { poolLoader.loadAssetsHookForTesting }
        set { poolLoader.loadAssetsHookForTesting = newValue }
    }
    // Tests can replace the pool refill to simulate an old loadMore returning late.

    var loadMoreAssetsHookForTesting: ((PlaybackSource) async throws -> [Asset])? {
        get { poolLoader.loadMoreAssetsHookForTesting }
        set { poolLoader.loadMoreAssetsHookForTesting = newValue }
    }
    // Tests can stub out the first-screen download so unit tests do not hit the network.

    var initialPhotoLoadHookForTesting: ((String) async -> Void)? = nil
    // Tests can stub out the background preload so state-flow checks see no extra downloads.

    var backgroundPreloadHookForTesting: (([Asset], Int, Int) async -> Void)? = nil
    var indexChangePhotoLoadHookForTesting: ((String, ThumbnailSize) async -> Void)? = nil
    // Tests can use a fixed clock to verify the scene publish latency manifest.

    var playbackManifestTimestampProviderForTesting: (() -> TimeInterval)? = nil
    var scenePresentationTimestampProviderForTesting: (() -> TimeInterval)? = nil
    // Tests can stub out the post-transition window prefetch so unit tests do not hit the network; it also skips the
    // first-screen commit.

    var transitionWindowPreloadHookForTesting: (([Asset], Int, Int) async -> Void)? = nil
    // Vision debug state is only for the panel; it does not change playback logic.

    @Published private(set) var visionFaceAuditState: VisionFaceAuditState = .idle
    private var visionFaceAuditTask: Task<Void, Never>? = nil
    #endif
    // Defaults to the random source and a new resolver, so the old random entry point still works.
    init(
        source: PlaybackSource = .random,
        resolver: PlaybackPoolResolver? = nil,
        faceBoxService: AssetFaceBoxService? = nil,
        settingsStore: PlaybackSettingsStore? = nil,
        observeSettingsChanges: Bool? = nil
    ) {
        self.poolLoader = PlaybackPoolLoader(
            source: source, resolver: resolver ?? PlaybackPoolResolver(),
            faceBoxService: faceBoxService ?? AssetFaceBoxService(),
            maximumAssetCount: Self.maximumPlaybackPoolAssetCount
        )
        self.playbackSettingsStore = settingsStore ?? PlaybackSettingsStore()
        // Read playback settings once at creation so changes from the settings page reach playback.
        let settings = playbackSettingsStore.load() ?? PlaybackSettings()
        self.isAutoPlay = settings.autoPlayEnabled
        self.autoPlayInterval = PlaybackIntervalPolicy.migratedLegacyInterval(settings.intervalSeconds)
        self.playbackDisplayMode = settings.displayMode
        let isRunningXCTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let shouldObserveSettingsChanges =
            observeSettingsChanges
            ?? Self.shouldObserveSettingsChangesByDefault(
                isDebugBuild: Self.isDebugBuild,
                isRunningXCTest: isRunningXCTest
            )
        guard shouldObserveSettingsChanges else { return }
        serverConfigurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .serverConfigurationWillChange, object: nil, queue: nil
        ) { [weak self] _ in
            // Settings posts on the main actor; an asynchronous hop would admit old IDs on the new server.
            MainActor.assumeIsolated {
                self?.resetPlaybackSourceState(to: .random, invalidationReason: .serverChanged)
            }
        }
        playbackSettingsChangeObserver = NotificationCenter.default.addObserver(
            forName: .playbackSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                notification.userInfo?[PlaybackSettingsStore.changedStoreKeyUserInfoKey] as? String
                    == self.playbackSettingsStore.notificationScope,
                let settings = notification.userInfo?[PlaybackSettingsStore.changedSettingsUserInfoKey]
                    as? PlaybackSettings
            else {
                return
            }
            Task { @MainActor [weak self] in
                self?.applyPlaybackSettings(settings)
            }
        }
    }

    deinit {
        refillTask?.task.cancel()
        faceBoxTopUpTask?.cancel()
        #if DEBUG
        automaticFadeMidpointPauseTask?.cancel()
        #endif
        if let playbackSettingsChangeObserver {
            NotificationCenter.default.removeObserver(playbackSettingsChangeObserver)
        }
        if let serverConfigurationChangeObserver {
            NotificationCenter.default.removeObserver(serverConfigurationChangeObserver)
        }
    }

    // Only isolate global notifications for Debug tests; Release must sync product settings even when launched by
    // XCTest.
    static func shouldObserveSettingsChangesByDefault(
        isDebugBuild: Bool,
        isRunningXCTest: Bool
    ) -> Bool {
        !isDebugBuild || !isRunningXCTest
    }

    private static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    func updateSmartFillSurface(
        _ surface: PlaybackSmartFillSurface,
        protectionSnapshot: PlaybackProtectionSnapshot
    ) {
        guard candidateProgression.updatePlanningContext(surface: surface, protectionSnapshot: protectionSnapshot)
        else {
            return
        }
        playbackSession.updateFutureProtectionSnapshot(protectionSnapshot)
        playbackSession.updatePresentationSurface(surface, protectionSnapshot: protectionSnapshot)
        syncPlaybackReadbackFromSession()
        scheduleSmartFillInitialSceneActivationIfNeeded()
        refreshPreparedSmartFillSceneRingIfPossible()
    }

    #if DEBUG
    func updateSmartFillSurfaceForTesting(_ surface: PlaybackSmartFillSurface) {
        updateSmartFillSurface(surface, protectionSnapshot: PlaybackProtectionSnapshot(regions: []))
    }

    var smartFillCandidateSummaryBuildCountForTesting: Int {
        smartFillCandidateSummaryBuildCountForTestingStorage
    }

    func resetSmartFillCandidateSummaryBuildCountForTesting() {
        smartFillCandidateSummaryBuildCountForTestingStorage = 0
    }

    func resetSmartFillMainActorPlannerCallCountsForTesting() {
        smartFillMainActorPlannerCallCountsForTesting = [:]
    }

    func smartFillMainActorPlannerCallCountForTesting(
        _ callSite: SmartFillMainActorPlannerCallSite
    ) -> Int {
        smartFillMainActorPlannerCallCountsForTesting[callSite, default: 0]
    }

    func capturePreparedSmartFillPlanRequestForTesting(startingAt startIndex: Int) -> SmartFillPreparedPlanRequest? {
        capturePreparedSmartFillPlanRequest(startingAt: startIndex)
    }

    @discardableResult
    func applyPreparedSmartFillPlanResultForTesting(
        _ result: SmartFillPreparedPlanResult,
        request: SmartFillPreparedPlanRequest
    ) -> SmartFillPreparedPlanApplicationOutcome {
        applyPreparedSmartFillPlanResultIfFresh(result, request: request)
    }

    struct SmartFillScenePlanComparisonForTesting: Equatable {
        let selectedAssetIds: [String]
        let slotPlanning: [PlaybackPlanningSnapshot]
        let readback: PlaybackSmartFillSceneReadback
        let slotRoles: [PlaybackSmartFillSlotRole]
        let layoutVariant: PlaybackSmartFillLayoutVariant
        let ratioPreset: String
        let fallbackCategory: PlaybackSmartFillFallbackCategory
        let nextCandidateCursorOffset: Int
    }

    func makeSmartFillScenePlanComparisonForTesting(startingAt startIndex: Int)
        -> SmartFillScenePlanComparisonForTesting?
    {
        guard let plan = makeSmartFillScenePlan(startingAt: startIndex, callSite: .requestScene),
            let readback = plan.scene.smartFillReadback
        else {
            return nil
        }
        return SmartFillScenePlanComparisonForTesting(
            selectedAssetIds: plan.scene.assetIds,
            slotPlanning: plan.scene.photoSlots.map(\.planning),
            readback: readback,
            slotRoles: readback.slotRoles,
            layoutVariant: readback.layoutVariant,
            ratioPreset: readback.ratioPreset,
            fallbackCategory: readback.fallbackCategory,
            nextCandidateCursorOffset: plan.nextCandidateCursorOffset
        )
    }

    var hasInFlightPreparedPlanningForTesting: Bool { candidateProgression.hasInFlightPlanningForTesting }

    var preparedSmartFillNextAssetIdsForTesting: [String]? {
        playbackSession.preparedNext?.scene.assetIds
    }

    var preparedSmartFillNextSourceCursorForTesting: Int? {
        playbackSession.preparedNext?.cursorEffect?.sourceCursor
    }

    var preparedSmartFillNextTargetIndexForTesting: Int? {
        playbackSession.preparedNext?.targetIndex
    }

    var currentPreparedSmartFillSourceCursorForTesting: Int? {
        currentPreparedSmartFillSourceCursor()
    }

    var playbackSceneCountForTesting: Int {
        playbackSession.sceneCount
    }

    func clearPreparedSmartFillRingForTesting() {
        cancelSmartFillPreparedRingRefreshTask()
        guard let fingerprint = makePreparedSmartFillSceneFingerprint(),
            !assets.isEmpty
        else {
            return
        }
        playbackSession.clearPreparedNextForTesting(
            fingerprint: fingerprint, sourceCursor: normalizedCandidateCursorIndex())
    }
    #endif

    #if DEBUG
    func replacePlaybackAssetsForTesting(_ newAssets: [Asset]) {
        applyPlaybackAssets(newAssets, invalidationReason: .poolReloaded)
    }

    // Raw fixture writes preserve the existing session, cursor and publication count.
    func overwritePlaybackPoolWithoutResetForTesting(_ newAssets: [Asset]) {
        poolLoader.replaceAssets(newAssets, update: applyPlaybackPoolUpdate)
    }

    func setPlaybackLoadingForTesting(_ value: Bool) {
        poolLoader.setLoadingForTesting(value, update: applyPlaybackPoolUpdate)
    }

    func setPlaybackLoadingMoreForTesting(_ value: Bool) {
        poolLoader.setLoadingMoreForTesting(value, update: applyPlaybackPoolUpdate)
    }
    #endif

    private func publishPlaybackPosition() {
        currentIndex = playbackSession.currentIndex
        targetIndex = playbackSession.targetIndex
        targetTransitionToken = playbackSession.targetTransitionToken
    }

    private func publishScenePresentationChange() {
        scenePresentationRevision = UUID()
    }

    private func adjustCandidateCursorAfterRemovingPrefix(_ removeCount: Int) {
        candidateProgression.adjustAfterRemovingPrefix(removeCount, remainingAssets: assets)
    }

    private func adjustSmartFillCursorAfterAppendingLoadMore(oldCount: Int, appendedCount: Int) {
        guard isSmartFillPlanningEnabled, isSoloOnlyPlaybackSource else { return }
        switch candidateProgression.resumeAfterAppendingLoadMore(
            oldCount: oldCount, appendedCount: appendedCount, assetCount: assets.count
        ) {
        case .unchanged:
            return
        case .cleared:
            logPendingSmartFillCursorResumeCleared(reason: "noUnseenAssets")
        case .resumed:
            if let fingerprint = makePreparedSmartFillSceneFingerprint() {
                playbackSession.invalidatePreparedSceneRing(ifNeededFor: fingerprint)
            }
            refreshPreparedSmartFillSceneRingIfPossible()
        }
    }

    private func clearPendingSmartFillCursorResumeAfterLoadMore(reason: String) {
        guard candidateProgression.clearPendingLoadMoreResume() else { return }
        logPendingSmartFillCursorResumeCleared(reason: reason)
    }

    private func logPendingSmartFillCursorResumeCleared(reason: String) {
        logger.notice(
            "smartfill loadMore hold marker cleared reason=\(reason, privacy: .public) assetCount=\(self.assets.count, privacy: .public) candidateCursorIndex=\(self.candidateProgression.currentCursorIndex, privacy: .public)"
        )
    }

    var candidateProgressIndexForLoadMore: Int {
        candidateProgression.progressIndexForLoadMore(assetCount: assets.count)
    }

    static func emptyPlaybackMessage(
        for reason: PlaybackPoolEmptyReason?,
        source: PlaybackSource
    ) -> String {
        PlaybackPoolLoader.emptyMessage(for: reason, source: source)
    }

    // Each loader mutation publishes synchronously; append and trim remain separate emissions.
    private func applyPlaybackPoolUpdate(_ update: PlaybackPoolLoader.Update) {
        switch update {
        case .assets(let newAssets):
            assets = newAssets
        case .loading(let value):
            isLoading = value
        case .loadingMore(let value):
            isLoadingMore = value
        case .emptyMessage(let message):
            emptyPlaybackMessage = message
        case .replacePool(let newAssets, let reason):
            applyPlaybackAssets(newAssets, invalidationReason: reason)
        case .replaceInitialPool(let newAssets, let identity):
            applyPlaybackAssets(newAssets, invalidationReason: .poolReloaded)
            poolLoader.recordAppliedInitialLoad(identity, context: playbackPoolSessionContext)
        case .startupPhase(let phase):
            recordSmartFillStartupRuntimePhase(phase)
        case .resumeFilteredCursor(let oldCount, let appendedCount):
            adjustSmartFillCursorAfterAppendingLoadMore(oldCount: oldCount, appendedCount: appendedCount)
        case .clearPendingCursorResume(let reason):
            clearPendingSmartFillCursorResumeAfterLoadMore(reason: reason)
        case .evictCachedAssets(let assetIDs):
            downloadManager.clearCacheFromDisk(assetIds: assetIDs)
        case .adjustCursorAfterTrim(let removeCount):
            adjustCandidateCursorAfterRemovingPrefix(removeCount)
        case .syncReadback:
            syncPlaybackReadbackFromSession()
        case .faceBoxesAdded:
            // A scene prepared before the boxes arrived is stale: it was cropped without them.
            refreshPreparedSmartFillSceneRingIfPossible()
        case .refillFinished(let source, let addedCount, let dedupedCount):
            if addedCount > 0, playbackSession.isWaitingForAutomaticPlan {
                // The new photos made the running plan stale, and nothing else would wake up autoplay waiting for it.
                refreshPreparedSmartFillSceneRingIfPossible()
            }
            logger.info(
                "load more end source=\(source, privacy: .public) addedCount=\(addedCount, privacy: .public) dedupedCount=\(dedupedCount, privacy: .public) finalCount=\(self.assets.count, privacy: .public) currentIndex=\(self.currentIndex, privacy: .public) currentAssetId=\(self.assetIdLogValue(at: self.currentIndex), privacy: .private)"
            )
        #if DEBUG
        case .sequenceEvent(let event):
            logQAPlaybackSequenceEventIfNeeded(event)
        #endif
        }
    }

    // Read the assetId for logs safely, so debug logging cannot crash on an out-of-range index.

    private func assetId(at index: Int) -> String? {
        scene(at: index)?.primaryAssetId
    }

    func assetIds(in range: ClosedRange<Int>) -> [String] {
        playbackSession.assetIds(in: range)
    }

    private func assetIdLogValue(at index: Int) -> String {
        assetId(at: index) ?? "nil"
    }

    func sceneIdLogValue(at index: Int) -> String {
        scene(at: index)?.id ?? "nil"
    }

    // To find repeated playback, filter by the display asset's assetId; do not look only at currentIndex.

    func logDisplayedAsset(
        reason: String,
        previousIndex: Int,
        previousAssetId: String?,
        requestedIndex: Int,
        displayedIndex: Int
    ) {
        guard let displayedScene = scene(at: displayedIndex),
            let displayedAssetId = displayedScene.primaryAssetId
        else {
            logger.warning(
                "display asset skipped reason=\(reason, privacy: .public) requestedIndex=\(requestedIndex, privacy: .public) displayedIndex=\(displayedIndex, privacy: .public) assetCount=\(self.assets.count, privacy: .public)"
            )
            return
        }

        let previousAssetIdText = previousAssetId ?? "nil"
        let requestedAssetIdText = assetIdLogValue(at: requestedIndex)
        let requestedSceneIdText = sceneIdLogValue(at: requestedIndex)
        logger.notice(
            "display asset reason=\(reason, privacy: .public) displayedIndex=\(displayedIndex, privacy: .public) displayedSceneId=\(displayedScene.id, privacy: .private) displayedAssetId=\(displayedAssetId, privacy: .private) previousIndex=\(previousIndex, privacy: .public) previousAssetId=\(previousAssetIdText, privacy: .private) requestedIndex=\(requestedIndex, privacy: .public) requestedSceneId=\(requestedSceneIdText, privacy: .private) requestedAssetId=\(requestedAssetIdText, privacy: .private) fallbackReason=\(displayedScene.fallbackReason.rawValue, privacy: .public) assetCount=\(self.assets.count, privacy: .public) soloOnly=\(self.isSoloOnlyPlaybackSource ? "true" : "false", privacy: .public)"
        )
        #if DEBUG
        logQAPlaybackSequenceIfNeeded(
            displayedScene: displayedScene,
            displayedAssetId: displayedAssetId
        )
        #endif
    }

    #if DEBUG
    private var isQAPlaybackSequenceEvidenceEnabled: Bool {
        qaPlaybackSequenceEvidenceEnabledForTesting
            || PlatformCompat.shouldRecordPlaybackSequenceForTesting
    }

    private func logQAPlaybackSequenceIfNeeded(
        displayedScene: PlaybackScene,
        displayedAssetId: String
    ) {
        guard isQAPlaybackSequenceEvidenceEnabled else { return }

        let result = runtimeEvidenceRecorder.recordPlaybackSequence(
            PlaybackSequenceDebugRecordInput(
                sceneId: displayedScene.id,
                displayedAssetId: displayedAssetId,
                primaryAssetId: displayedScene.primaryAssetId,
                slotAssetIds: displayedScene.assetIds,
                assetCount: assets.count,
                soloOnly: isSoloOnlyPlaybackSource,
                displayMode: playbackDisplayMode.rawValue,
                sourceSummary: logName(for: source)
            ),
            writesFile: PlatformCompat.shouldRecordPlaybackSequenceForTesting
        )
        guard let result else { return }

        // QA reads the simulator unified log; do not fall back to print, or smoke capture becomes unreliable.
        if let qaPlaybackSequenceOSLogEmitterForTesting {
            qaPlaybackSequenceOSLogEmitterForTesting(result.osLogLine)
        } else {
            qaPlaybackSequenceLogger.notice("\(result.osLogLine, privacy: .public)")
        }

        if result.didCreateEvidenceFile {
            qaPlaybackSequenceLogger.notice(
                "qa_playback_sequence_evidence_file relativePath=\(result.evidenceRelativePath, privacy: .public)"
            )
        }
    }

    func logQAPlaybackSequenceEventIfNeeded(_ event: PlaybackSequenceDebugEventInput) {
        guard isQAPlaybackSequenceEvidenceEnabled else { return }

        let result = runtimeEvidenceRecorder.recordPlaybackSequenceEvent(
            event, writesFile: PlatformCompat.shouldRecordPlaybackSequenceForTesting
        )
        guard let result else { return }

        if let qaPlaybackSequenceOSLogEmitterForTesting {
            qaPlaybackSequenceOSLogEmitterForTesting(result.osLogLine)
        } else {
            qaPlaybackSequenceLogger.notice("\(result.osLogLine, privacy: .public)")
        }

        if result.didCreateEvidenceFile {
            qaPlaybackSequenceLogger.notice(
                "qa_playback_sequence_evidence_file relativePath=\(result.evidenceRelativePath, privacy: .public)"
            )
        }
    }

    #endif

    // On re-entering the page, refresh the autoplay toggle and interval from local settings.
    func refreshAutoPlaySettingsFromStore() {
        applyPlaybackSettings(playbackSettingsStore.load() ?? PlaybackSettings())
    }

    func rebuildCurrentSceneForDisplayModeChange() {
        guard !assets.isEmpty,
            let currentScene = playbackSession.currentScene,
            let anchorAssetId = visibleOverlayState?.ownerPrimaryAssetId ?? currentScene.primaryAssetId,
            let anchorIndex = assets.firstIndex(where: { $0.id == anchorAssetId })
        else {
            return
        }

        let anchorAsset = assets[anchorIndex]
        let displayedBeforeCurrent = displayedAssetIdsBeforeCurrentScene()
        let replacementPlan = currentDisplayModeScenePlan(
            anchorAsset: anchorAsset,
            anchorIndex: anchorIndex,
            displayedBeforeCurrent: displayedBeforeCurrent,
            protectionSnapshot: currentScene.protectionSnapshot
        )
        let displayedAssetIdsAfterRebuild = displayedBeforeCurrent.union(replacementPlan.displayedAssetIds)

        guard playbackSession.replaceCurrentDisplayContent(with: replacementPlan.scene) else { return }

        cancelSmartFillPreparedRingRefreshTask()
        candidateProgression.cancelPendingSelection()
        runtimeEvidenceRecorder.resetActionTimings()
        candidateProgression.replaceCurrentSelection(
            in: assets, startingAt: anchorIndex, advancingBy: replacementPlan.nextCandidateCursorOffset,
            displayedAssetIdsAfterRebuild: displayedAssetIdsAfterRebuild
        )
        playbackSession.invalidate(reason: .poolReloaded)
        syncPlaybackReadbackFromSession()
        refreshPreparedSmartFillSceneRingIfPossible()
    }

    private func currentDisplayModeScenePlan(
        anchorAsset: Asset,
        anchorIndex: Int,
        displayedBeforeCurrent: Set<String>,
        protectionSnapshot: PlaybackProtectionSnapshot
    ) -> SmartFillScenePlan {
        if playbackDisplayMode == .smartFill,
            let plan = makeSmartFillScenePlan(
                startingAt: anchorIndex,
                displayedAssetIdsForExclusion: displayedBeforeCurrent,
                callSite: .displayModeProtectionRebuild
            ),
            plan.scene.smartFillReadback?.fallbackCategory == PlaybackSmartFillFallbackCategory.none
        {
            return plan
        }

        return singlePhotoScenePlan(
            anchorAsset: anchorAsset,
            protectionSnapshot: protectionSnapshot
        )
    }

    private func singlePhotoScenePlan(
        anchorAsset: Asset,
        protectionSnapshot: PlaybackProtectionSnapshot
    ) -> SmartFillScenePlan {
        let scene = PlaybackScene(
            primaryAsset: anchorAsset,
            protectionSnapshot: protectionSnapshot
        )
        return SmartFillScenePlan(
            scene: scene,
            nextCandidateCursorOffset: 1,
            displayedAssetIds: [anchorAsset.id]
        )
    }

    private func displayedAssetIdsBeforeCurrentScene() -> Set<String> {
        let current = max(0, min(currentIndex, playbackSession.sceneCount))
        guard current > 0 else { return [] }
        return Set(playbackSession.assetIds(in: 0...(current - 1)))
    }

    // After the settings page clears the cache and returns, force-reload the current photo; this does not rely on the
    // slide-change path.

    func forceReloadCurrentAssetAfterCacheClear() async {
        let generation = playbackSourceGeneration
        guard let currentId = safeCurrentScene?.primaryAssetId else { return }
        await downloadManager.loadPhoto(assetId: currentId, size: .fullsize, priority: .high)
        guard generation == playbackSourceGeneration else { return }
        await downloadManager.loadPhoto(assetId: currentId, size: .preview, priority: .high)
    }

    #if DEBUG
    private func playbackImageRequestLifecycleModeForDiagnostics(scene: PlaybackScene)
        -> PlaybackImageRequestLifecycleMode
    {
        sceneUsesSmartFillSlotReadiness(scene) ? .smartfill : .single
    }

    private func recordPlaybackImageRequestLifecycleContextForDiagnostics(
        assetId: String,
        size: ThumbnailSize,
        scene: PlaybackScene,
        role: PlaybackImageRequestLifecycleRole,
        navigationToken: UUID
    ) {
        downloadManager.recordPlaybackImageRequestLifecycleContextForDiagnostics(
            assetId: assetId,
            size: size,
            mode: playbackImageRequestLifecycleModeForDiagnostics(scene: scene),
            role: role,
            navigationToken: navigationToken,
            sceneId: scene.id
        )
    }

    private func recordPreloadWindowLifecycleContextsForDiagnostics(
        assets: [Asset],
        currentIndex: Int,
        preloadCount: Int,
        size: ThumbnailSize
    ) {
        guard !assets.isEmpty,
            currentIndex >= 0,
            currentIndex < assets.count,
            preloadCount >= 0
        else {
            return
        }
        let startIndex = max(0, currentIndex - 2)
        let endIndex = min(currentIndex + preloadCount, assets.count - 1)
        guard startIndex <= endIndex else { return }
        let mode: PlaybackImageRequestLifecycleMode =
            smartFillSurface != nil && isSmartFillPlanningEnabled
            ? .smartfill
            : .single
        for index in startIndex...endIndex {
            downloadManager.recordPlaybackImageRequestLifecycleContextForDiagnostics(
                assetId: assets[index].id,
                size: size,
                mode: mode,
                role: .next,
                navigationToken: targetTransitionToken,
                sceneId: "preload-window"
            )
        }
    }
    #endif

    private func loadIndexChangePhoto(assetId: String, size: ThumbnailSize) async {
        #if DEBUG
        if let indexChangePhotoLoadHookForTesting {
            await indexChangePhotoLoadHookForTesting(assetId, size)
            return
        }
        #endif
        await downloadManager.loadPhoto(assetId: assetId, size: size, priority: .high)
    }

    func loadSceneAssetsForTransition(
        _ scene: PlaybackScene,
        isPreviousTransition: Bool = false,
        navigationToken: UUID? = nil
    ) async {
        let needsPreview = sceneNeedsPreviewForPlayback(scene)
        for asset in scene.photoSlots.map(\.asset) {
            #if DEBUG
            let roleForDiagnostics: PlaybackImageRequestLifecycleRole = isPreviousTransition ? .previous : .incoming
            recordPlaybackImageRequestLifecycleContextForDiagnostics(
                assetId: asset.id,
                size: .fullsize,
                scene: scene,
                role: roleForDiagnostics,
                navigationToken: navigationToken ?? targetTransitionToken
            )
            #endif
            await loadIndexChangePhoto(assetId: asset.id, size: .fullsize)
            if needsPreview {
                #if DEBUG
                recordPlaybackImageRequestLifecycleContextForDiagnostics(
                    assetId: asset.id,
                    size: .preview,
                    scene: scene,
                    role: roleForDiagnostics,
                    navigationToken: navigationToken ?? targetTransitionToken
                )
                #endif
                await loadIndexChangePhoto(assetId: asset.id, size: .preview)
            }
        }
    }

    func loadInitialSceneAssetsForPlayback(_ scene: PlaybackScene) async {
        let needsPreview = sceneNeedsPreviewForPlayback(scene)
        for asset in scene.photoSlots.map(\.asset) {
            #if DEBUG
            if let initialPhotoLoadHookForTesting {
                await initialPhotoLoadHookForTesting(asset.id)
                continue
            }
            #endif
            #if DEBUG
            recordPlaybackImageRequestLifecycleContextForDiagnostics(
                assetId: asset.id,
                size: .fullsize,
                scene: scene,
                role: .current,
                navigationToken: targetTransitionToken
            )
            #endif
            await downloadManager.loadPhoto(assetId: asset.id, size: .fullsize, priority: .high)
            if needsPreview {
                #if DEBUG
                recordPlaybackImageRequestLifecycleContextForDiagnostics(
                    assetId: asset.id,
                    size: .preview,
                    scene: scene,
                    role: .current,
                    navigationToken: targetTransitionToken
                )
                #endif
                await downloadManager.loadPhoto(assetId: asset.id, size: .preview, priority: .high)
            }

        }
    }

    @discardableResult
    func preloadSmartFillCandidateWindowIfNeeded(
        startingAt startIndex: Int,
        excludingDisplayedAssets: Bool = true
    ) async -> Bool {
        guard smartFillSurface != nil,
            isSmartFillPlanningEnabled,
            !assets.isEmpty
        else {
            return false
        }

        let candidateAssets = smartFillCandidateAssets(
            startingAt: startIndex,
            excludingDisplayedAssets: excludingDisplayedAssets
        )
        guard candidateAssets.count > 1 else { return false }

        var didRequestLoad = false
        for asset in candidateAssets {
            if !downloadManager.isReady(assetId: asset.id, size: .fullsize) {
                #if DEBUG
                downloadManager.recordPlaybackImageRequestLifecycleContextForDiagnostics(
                    assetId: asset.id,
                    size: .fullsize,
                    mode: .smartfill,
                    role: .next,
                    navigationToken: targetTransitionToken,
                    sceneId: "smartfill-candidate-window"
                )
                #endif
                await loadIndexChangePhoto(assetId: asset.id, size: .fullsize)
                didRequestLoad = true
            }
        }
        return didRequestLoad
    }

    /// Only committed non-first-screen transitions run the window prefetch; the visible first-screen commit skips it so
    /// it does not compete for first-scene resources.

    func preloadPlaybackWindowAfterTransitionIfReady() async {
        guard !assets.isEmpty,
            let currentScene = safeCurrentScene,
            isSceneReadyForPlayback(currentScene)
        else {
            return
        }

        let assetsAtTransition = assets
        let currentIndexAtTransition = currentIndex
        let preloadCountAtTransition = preloadCount
        #if DEBUG
        if let transitionWindowPreloadHookForTesting {
            await transitionWindowPreloadHookForTesting(
                assetsAtTransition,
                currentIndexAtTransition,
                preloadCountAtTransition
            )
            return
        }
        #endif
        #if DEBUG
        recordPreloadWindowLifecycleContextsForDiagnostics(
            assets: assetsAtTransition,
            currentIndex: currentIndexAtTransition,
            preloadCount: preloadCountAtTransition,
            size: .fullsize
        )
        #endif
        await downloadManager.preloadPhotos(
            assets: assetsAtTransition,
            currentIndex: currentIndexAtTransition,
            preloadCount: preloadCountAtTransition,
            size: .fullsize
        )
        #if DEBUG
        recordPreloadWindowLifecycleContextsForDiagnostics(
            assets: assetsAtTransition,
            currentIndex: currentIndexAtTransition,
            preloadCount: preloadCountAtTransition,
            size: .preview
        )
        #endif
        await downloadManager.preloadPhotos(
            assets: assetsAtTransition,
            currentIndex: currentIndexAtTransition,
            preloadCount: preloadCountAtTransition,
            size: .preview
        )
    }

    @discardableResult
    private func rebuildInitialSmartFillSceneIfPossible(
        invalidationReason: PlaybackSessionInvalidationReason
    ) -> Bool {
        guard
            let initialSmartFillPlan = makeSmartFillScenePlan(
                startingAt: 0,
                excludingDisplayedAssets: false,
                callSite: .initialSmartFillRebuild
            )
        else {
            return false
        }

        candidateProgression.recordInitialSelection(initialSmartFillPlan.displayedAssetIds)
        resetCandidateCursor(nextCandidateCursorOffset: initialSmartFillPlan.nextCandidateCursorOffset)
        playbackSession.rebuildInitialScene(
            with: assets,
            initialScene: initialSmartFillPlan.scene,
            reason: invalidationReason
        )
        syncPlaybackReadbackFromSession()
        refreshPreparedSmartFillSceneRingIfPossible()
        return true
    }

    private func scheduleSmartFillInitialSceneActivationIfNeeded() {
        guard smartFillSurface != nil,
            isSmartFillPlanningEnabled,
            !assets.isEmpty,
            currentIndex == 0
        else {
            return
        }
        let currentReadback = playbackSession.currentScene?.smartFillReadback
        guard currentReadback == nil || currentReadback?.fallbackReason == .imageNotReady else {
            return
        }

        scenePresentationEffectExecutor.scheduleSurfaceActivation {
            if self.rebuildInitialSmartFillSceneIfPossible(invalidationReason: .poolReloaded) {
                return self.currentSceneDownloadCompletion
            }
            return nil
        }
    }

    #if DEBUG
    func synchronizePlaybackReadbackForTesting(token: UUID, targetIndex: Int) async {
        _ = token
        _ = targetIndex
        syncPlaybackReadbackFromSession()
    }
    #endif

    // Run the Vision MVP only on the current asset; do not scan the whole pool.

    #if DEBUG
    func refreshVisionFaceAuditForCurrentAsset() async {
        // Cancel any unfinished face-count task first, so a slow photo does not write onto a new one.
        visionFaceAuditTask?.cancel()
        visionFaceAuditTask = nil

        guard shouldRunDebugVisionFaceAudit else {
            // Do not run Vision outside soloOnly, even if the caller missed the playback-mode check.

            visionFaceAuditState = .idle
            return
        }

        guard let asset = safeCurrentAsset else {
            visionFaceAuditState = .idle
            return
        }

        let candidateURLs = visionFaceAuditCandidateURLs(for: asset.id)
        guard !candidateURLs.isEmpty else {
            visionFaceAuditState = .waitingForImage
            return
        }

        visionFaceAuditState = .running
        let assetId = asset.id

        let task = Task {
            let state = await VisionFaceAuditService.audit(
                assetId: assetId,
                candidateURLs: candidateURLs
            )

            guard !Task.isCancelled else { return }
            guard self.safeCurrentAsset?.id == assetId else { return }
            self.visionFaceAuditState = state
        }

        visionFaceAuditTask = task
        await task.value
    }
    #endif

    // Clear local face-count state when debugging is turned off, the source changes, or the page is left.
    #if DEBUG
    func clearVisionFaceAuditState() {
        visionFaceAuditTask?.cancel()
        visionFaceAuditTask = nil
        visionFaceAuditState = .idle
    }
    #endif
    /// Executes a reducer-authorized new-target command; readiness belongs to the renderer barrier.
    func requestAutomaticSceneTarget() {
        guard isAutoPlay, !assets.isEmpty else { return }
        requestNextScene(isManual: false)
    }

    func makeKeepIds(currentIndex: Int) -> Set<String> {
        let sceneCount = playbackSession.sceneCount
        guard sceneCount > 0 else { return [] }
        guard currentIndex >= 0, currentIndex < sceneCount else {
            logger.warning(
                "make keep ids invalid currentIndex=\(currentIndex, privacy: .public) sceneCount=\(sceneCount, privacy: .public)"
            )
            return []
        }

        let start = max(0, currentIndex - preloadCount)

        let end = min(sceneCount - 1, currentIndex + preloadCount)

        guard start <= end else {
            logger.warning(
                "make keep ids invalid range currentIndex=\(currentIndex, privacy: .public) sceneCount=\(sceneCount, privacy: .public) start=\(start, privacy: .public) end=\(end, privacy: .public)"
            )
            return []
        }
        var keepIds = Set(assetIds(in: start...end))
        keepIds.formUnion(playbackSession.retainedAssetIds)
        if let pendingScene = playbackSession.pendingTransition?.scene {
            keepIds.formUnion(PlaybackScene.assetIds(in: [pendingScene]))
        }
        return keepIds
    }

    // Runtime messages get a stable localization template first, then format it, to avoid Chinese interpolated keys.

    private func formattedRetryMessage(_ localizationKey: String, retryCount: Int) -> String {
        let format = NSLocalizedString(localizationKey, comment: "")
        return String(
            format: format,
            locale: Locale.current,
            Int64(retryCount),
            Int64(SceneLifecycleContract.retryLimit)
        )
    }

    private func nextPhotoRetryingWhileCurrentKeepsPlayingMessage(retryCount: Int) -> String {
        formattedRetryMessage(
            "Next photo load failed, retrying (%lld/%lld); current photo keeps playing",
            retryCount: retryCount
        )
    }

    // Single entry point for recovery messages, so test branches do not write the property directly.
    private func updateAutoPlayRecoveryMessage(
        _ message: String,
        fallbackReason: PlaybackSceneFallbackReason = .none
    ) {
        autoPlayRecoveryMessage = message
        logger.notice(
            "autoplay recovery message updated currentIndex=\(self.currentIndex, privacy: .public) currentSceneId=\(self.sceneIdLogValue(at: self.currentIndex), privacy: .private) currentAssetId=\(self.assetIdLogValue(at: self.currentIndex), privacy: .private) targetIndex=\(self.targetIndex, privacy: .public) targetSceneId=\(self.sceneIdLogValue(at: self.targetIndex), privacy: .private) targetAssetId=\(self.assetIdLogValue(at: self.targetIndex), privacy: .private) fallbackReason=\(fallbackReason.rawValue, privacy: .public)"
        )
    }

    #if DEBUG
    // UI tests only: inject a recovery message without advancing the state machine or hitting the network.

    func forceNextPhotoRecoveryMessageForTesting(retryCount: Int = 1) {
        updateAutoPlayRecoveryMessage(
            nextPhotoRetryingWhileCurrentKeepsPlayingMessage(retryCount: retryCount)
        )
    }
    #endif

    // Clear the message after a successful recovery, so old error text does not linger.
    private func clearAutoPlayRecoveryMessage() {
        autoPlayRecoveryMessage = nil
    }

    // Vision MVP tries preview before fullsize because preview is lighter.

    #if DEBUG
    private func visionFaceAuditCandidateURLs(for assetId: String) -> [(ThumbnailSize, URL)] {
        var candidates: [(ThumbnailSize, URL)] = []

        if let previewURL = downloadManager.findURL(assetId: assetId, size: .preview) {
            candidates.append((.preview, previewURL))
        }
        if let fullsizeURL = downloadManager.findURL(assetId: assetId, size: .fullsize) {
            candidates.append((.fullsize, fullsizeURL))
        }

        return candidates
    }
    #endif

    // Logs record only counts and mode, not the full filter, and take no part in business decisions.

    func logName(for source: PlaybackSource) -> String {
        PlaybackPoolLoader.logName(for: source)
    }
}

private extension MotionRenderRole {
    init(scenePresentationLayerRole role: PlaybackSessionEngine.ScenePresentationLayerRole) {
        switch role {
        case .stable:
            self = .settled
        case .outgoing:
            self = .outgoing
        case .incoming:
            self = .incoming
        }
    }
}

extension SlideShowViewModel {
    func syncPlaybackReadbackFromSession() {
        // If autoplay is off at startup, send that to the reducer first, so layers created or made Ready later inherit
        // the paused clock.

        if !isAutoPlay {
            executeScenePresentationEffects(
                playbackSession.reduceScenePresentation(
                    .suspend(.userPaused),
                    at: scenePresentationTimestamp()
                )
            )
        }
        if playbackSession.pendingTransition != nil {
            beginPendingScenePresentationIfNeeded()
        } else if playbackSession.isPresentationEmpty,
            let started = playbackSession.startScenePresentation(
                configuredInterval: autoPlayInterval,
                at: scenePresentationTimestamp()
            ),
            let scene = playbackSession.scene(for: started.identity)
        {
            scenePresentationEffectExecutor.beginBarrier(identity: started.identity, scene: scene)
            executeScenePresentationEffects(started.effects)
        }
        publishPlaybackPosition()
        #if DEBUG
        downloadManager.markPlaybackImageRequestLifecycleLateResultsForDiagnostics(
            currentNavigationToken: targetTransitionToken
        )
        #endif
        publishScenePresentationChange()
    }

    private func beginPendingScenePresentationIfNeeded() {
        guard let transition = playbackSession.pendingTransition else { return }
        let pendingCandidateAcceptance = candidateProgression.capturePendingAcceptance()
        guard
            let started = playbackSession.beginScenePresentation(
                for: transition,
                configuredInterval: autoPlayInterval,
                at: scenePresentationTimestamp()
            )
        else {
            runtimeEvidenceRecorder.discardActionTimestamp(for: transition.transaction.id)
            return
        }
        recordScenePublishTiming(for: transition)
        candidateProgression.accept(
            pendingCandidateAcceptance, appendsNewTailScene: started.appendsNewTailScene, assetCount: assets.count)
        if !applySmartFillMotionLookaheadPreparedPlanIfReady() {
            refreshPreparedSmartFillSceneRingIfPossible()
        }
        scenePresentationEffectExecutor.beginBarrier(identity: started.identity, scene: transition.scene)
        executeScenePresentationEffects(started.effects)
    }

    func toggleAutoPlayFromUserInteraction() {
        #if DEBUG
        if !isAutoPlay { didReceiveFirstUserPlayForTesting = true }
        #endif
        updateAutoPlayEnabled(!isAutoPlay, persistPreference: true)
    }

    func applyPlaybackSettings(_ settings: PlaybackSettings) {
        updateAutoPlayEnabled(settings.autoPlayEnabled, persistPreference: false)
        autoPlayInterval = PlaybackIntervalPolicy.migratedLegacyInterval(settings.intervalSeconds)
        let previousDisplayMode = playbackDisplayMode
        playbackDisplayMode = settings.displayMode
        if previousDisplayMode != playbackDisplayMode {
            rebuildCurrentSceneForDisplayModeChange()
            topUpFaceBoxesIfNeeded()
        }
    }

    private func updateAutoPlayEnabled(_ enabled: Bool, persistPreference: Bool) {
        guard isAutoPlay != enabled else {
            if persistPreference {
                var settings = playbackSettingsStore.load() ?? PlaybackSettings()
                settings.autoPlayEnabled = enabled
                playbackSettingsStore.save(settings)
            }
            return
        }
        #if DEBUG
        PlaybackLifecycleTimeline.shared.recordReceipt(
            enabled ? "continueReceived" : "pauseReceived", frame: lifecycleTimelineFrame(sceneRenderSnapshot))
        #endif
        isAutoPlay = enabled
        let event: PlaybackSessionEngine.ScenePresentationEvent =
            enabled
            ? .resume(.userPaused)
            : .suspend(.userPaused)
        executeScenePresentationEffects(
            playbackSession.reduceScenePresentation(
                event,
                at: scenePresentationTimestamp()
            )
        )
        publishScenePresentationChange()
        guard persistPreference else { return }
        var settings = playbackSettingsStore.load() ?? PlaybackSettings()
        settings.autoPlayEnabled = enabled
        playbackSettingsStore.save(settings)
    }

    func executeScenePresentationEffects(_ effects: [ScenePresentationEffect], shouldPublishChanges: Bool = true) {
        let images = ScenePresentationEffectExecutor.ImageLoading(
            loadInitialScene: { scene in
                await self.loadInitialSceneAssetsForPlayback(scene)
            },
            loadTransitionScene: { scene, isPrevious, navigationToken in
                await self.loadSceneAssetsForTransition(
                    scene, isPreviousTransition: isPrevious, navigationToken: navigationToken)
            },
            preloadCandidateWindow: {
                _ = await self.preloadSmartFillCandidateWindowIfNeeded(
                    startingAt: self.candidateProgression.currentCursorIndex)
            },
            preloadPlaybackWindow: {
                await self.preloadPlaybackWindowAfterTransitionIfReady()
            }
        )
        for effect in effects {
            scenePresentationEffectExecutor.execute(
                effect,
                scene: sceneForPresentationEffect(effect),
                isInitialScene: { identity in
                    self.playbackSession.isInitialPresentation(identity)
                },
                images: images,
                loadMore: { await self.loadMoreAssets() },
                forward: executeScenePresentationFacadeCommand
            )
        }
        if shouldPublishChanges {
            publishScenePresentationChange()
        }
        #if DEBUG
        scheduleAutomaticFadeMidpointPauseForTesting()
        #endif
    }

    private func sceneForPresentationEffect(_ effect: ScenePresentationEffect) -> PlaybackScene? {
        switch effect {
        case let .restartPreparation(request), let .download(request), let .retry(request, _):
            return playbackSession.scene(for: request.identity)
        default:
            return nil
        }
    }

    private func executeScenePresentationFacadeCommand(_ command: ScenePresentationEffectExecutor.FacadeCommand) {
        switch command {
        case let .plan(request):
            switch request.purpose {
            case .nextAutomaticTarget, .replaceExhaustedTarget:
                guard isAutoPlay else { return }
                pendingAutomaticScenePlanningRequest = request
                requestAutomaticSceneTarget()
            }
        case let .scheduleWakeUp(generation, deadline):
            scheduleScenePresentationWakeUp(generation: generation, deadline: deadline)
        case let .cancelWakeUp(generation):
            scenePresentationWakeUpScheduler.cancel(generation: generation)
        case let .cancelPlanning(identity):
            if pendingAutomaticScenePlanningRequest?.target.identity == identity {
                pendingAutomaticScenePlanningRequest = nil
            }
        case let .requestManualDirection(source):
            switch source {
            case .manualPrevious:
                requestPreviousScene()
            case .manualNext, .automatic:
                requestNextScene()
            }
        }
    }

    private func scheduleScenePresentationWakeUp(
        generation: UUID,
        deadline: TimeInterval
    ) {
        #if DEBUG
        guard scenePresentationTimestampProviderForTesting == nil else {
            scenePresentationWakeUpScheduler.scheduleWithoutSleepingForTesting(
                generation: generation, deadline: deadline)
            return
        }
        #endif
        scenePresentationWakeUpScheduler.schedule(generation: generation, deadline: deadline)
    }

    func rendererDecoded(_ identity: SceneRendererIdentity) {
        #if DEBUG
        PlaybackLifecycleTimeline.shared.rendererDecoded(identity)
        #endif
        let historyCountBefore = playbackSession.presentationHistoryCount
        runtimeEvidenceRecorder.recordRendererDecoded()
        guard case let .presentationReady(layerIdentity)? = scenePresentationEffectExecutor.rendererDecoded(identity)
        else {
            runtimeEvidenceRecorder.recordPresentationReadiness(
                isReady: false,
                historyUnchanged: playbackSession.presentationHistoryCount == historyCountBefore
            )
            publishScenePresentationChange()
            return
        }
        runtimeEvidenceRecorder.recordPresentationReadiness(
            isReady: true,
            historyUnchanged: playbackSession.presentationHistoryCount == historyCountBefore
        )
        guard
            let presentationIdentity = playbackSession.presentationIdentity(
                generation: layerIdentity.generation,
                sceneID: layerIdentity.sceneID
            )
        else {
            publishScenePresentationChange()
            return
        }
        executeScenePresentationEffects(
            playbackSession.reduceScenePresentation(
                .targetReady(presentationIdentity),
                at: scenePresentationTimestamp()
            )
        )
    }

    func incomingBecameVisible(_ layerIdentity: ScenePresentationLayerIdentity) {
        guard
            let commit = playbackSession.incomingBecameVisible(
                layerIdentity, at: scenePresentationTimestamp(),
                update: { update in
                    switch update {
                    case .effects(let effects):
                        executeScenePresentationEffects(effects)
                    case .committingScene(let scene):
                        #if DEBUG
                        if let identity = playbackSession.presentationIdentity(
                            generation: layerIdentity.generation, sceneID: layerIdentity.sceneID)
                        {
                            PlaybackLifecycleTimeline.shared.record(
                                "sceneCommitted",
                                frame: lifecycleTimelineFrame(sceneRenderSnapshot),
                                scene: PlaybackLifecycleTimeline.sceneKey(identity),
                                transitionScene: PlaybackLifecycleTimeline.sceneKey(identity),
                                transitionSource: playbackSession.lifecycleTimelineSourceForTesting(identity))
                        }
                        #endif
                        runtimeEvidenceRecorder.recordVisibleTickCommittedHistory()
                        for slot in scene?.photoSlots ?? [] {
                            recordSmartFillFirstImageDisplayed(assetId: slot.asset.id)
                        }
                    }
                }
            )
        else { return }
        let displayReason: String
        switch commit.source {
        case .manualNext:
            displayReason = "manual"
        case .manualPrevious:
            displayReason = "manual"
        case .autoplay:
            displayReason = "auto"
        case .none:
            displayReason = "initial"
        }
        logDisplayedAsset(
            reason: displayReason,
            previousIndex: commit.previousIndex,
            previousAssetId: commit.previousAssetID,
            requestedIndex: currentIndex,
            displayedIndex: currentIndex
        )
        requestLoadMoreAfterVisibleSceneIfNeeded(generation: commit.identity.generation)
        scenePresentationEffectExecutor.releaseBarrier(for: commit.identity)
        publishScenePresentationChange()
    }

    private func requestLoadMoreAfterVisibleSceneIfNeeded(generation: UUID) {
        let loadMoreProgressIndex = candidateProgressIndexForLoadMore
        let shouldTriggerLoadMore = Self.shouldTriggerLoadMore(
            assetCount: assets.count,
            newIndex: loadMoreProgressIndex,
            isSoloOnlyPlayback: isSoloOnlyPlaybackSource,
            soloOnlyRemainingTriggerCount: soloOnlyLoadMoreRemainingTriggerCount
        )
        #if DEBUG
        logQAPlaybackSequenceEventIfNeeded(
            .loadMoreDecision(
                assetCount: assets.count,
                candidateCursorIndex: candidateProgression.currentCursorIndex,
                candidateProgressIndexForLoadMore: loadMoreProgressIndex,
                soloOnly: isSoloOnlyPlaybackSource,
                isLoadingMore: isLoadingMore,
                shouldTrigger: shouldTriggerLoadMore,
                currentIndex: currentIndex,
                targetIndex: targetIndex,
                displayedAssetCount: runtimeEvidenceRecorder.displayedAssetRecordCount
            ))
        #endif
        guard shouldTriggerLoadMore, !isLoadingMore else { return }
        executeScenePresentationEffects(
            playbackSession.reduceScenePresentation(
                .loadMoreNeeded(generation: generation),
                at: scenePresentationTimestamp()
            )
        )
    }

    func makeSmartFillScenePlan(
        startingAt startIndex: Int,
        excludingDisplayedAssets: Bool = true,
        displayedAssetIdsForExclusion: Set<String>? = nil,
        callSite: SmartFillMainActorPlannerCallSite
    ) -> SmartFillScenePlan? {
        guard isSmartFillPlanningEnabled,
            let smartFillSurface,
            !assets.isEmpty,
            startIndex >= 0,
            startIndex < assets.count
        else {
            return nil
        }

        let candidateAssets = smartFillCandidateAssets(
            startingAt: startIndex,
            excludingDisplayedAssets: excludingDisplayedAssets,
            displayedAssetIdsForExclusion: displayedAssetIdsForExclusion
        )
        guard !candidateAssets.isEmpty else { return nil }

        recordSmartFillMainActorPlannerCall(callSite)
        let candidateSummaries = candidateAssets.map { smartFillCandidateSummary(for: $0) }
        let policy = PlaybackSmartFillLayoutPolicy.policy(for: smartFillSurface)
        recordSmartFillStartupRuntimePhase("firstScenePlanningStarted")
        let plannerResult = PlaybackSmartFillPlanner.plan(
            PlaybackSmartFillPlannerInput(
                surface: smartFillSurface,
                candidates: candidateSummaries,
                protectionSnapshot: smartFillProtectionSnapshot,
                policy: policy,
                playbackSessionSeed: "generation-\(playbackSourceGeneration)",
                sceneOrdinal: startIndex
            )
        )
        guard !plannerResult.slots.isEmpty else { return nil }

        var assetsByReference: [String: Asset] = [:]
        for (summary, asset) in zip(candidateSummaries, candidateAssets)
        where assetsByReference[summary.reference] == nil {
            assetsByReference[summary.reference] = asset
        }
        let photoSlots = plannerResult.slots.compactMap { slot -> PhotoSlot? in
            guard let asset = assetsByReference[slot.candidateReference] else { return nil }
            let candidate = candidateSummaries.first { $0.reference == slot.candidateReference }
            return PhotoSlot(
                id: "slot-\(slot.role.rawValue)-\(slot.candidateReference)",
                asset: asset,
                planning: PlaybackPlanningSnapshot.smartFill(
                    slot: slot,
                    plannerResult: plannerResult,
                    focalSummary: PlaybackCandidateProgression.smartFillFocalSummary(
                        faceRects: candidate?.faceRects ?? [],
                        subjectRects: candidate?.subjectRects ?? []
                    )
                )
            )
        }
        guard !photoSlots.isEmpty else { return nil }

        let readback = PlaybackSmartFillSceneReadback.fromPlannerResult(plannerResult)
        let prototypeScene = PlaybackScene(
            id: "scene-smartfill-\(photoSlots.first?.asset.id ?? "empty")",
            photoSlots: photoSlots,
            smartFillReadback: readback,
            planningSurface: smartFillSurface
        )
        recordSmartFillStartupFirstPlanMetrics(
            assetPoolSize: assets.count,
            eligibleCandidateCount: candidateSummaries.count,
            plannerResult: plannerResult
        )
        recordSmartFillStartupRuntimePhase("firstScenePlanned")
        return SmartFillScenePlan(
            scene: prototypeScene,
            nextCandidateCursorOffset: smartFillNextCandidateCursorOffset(
                candidateSummaries: candidateSummaries,
                plannerResult: plannerResult,
                fallbackCount: photoSlots.count
            ),
            displayedAssetIds: Set(prototypeScene.assetIds)
        )
    }

    private func recordSmartFillMainActorPlannerCall(_ callSite: SmartFillMainActorPlannerCallSite) {
        #if DEBUG
        smartFillMainActorPlannerCallCountsForTesting[callSite, default: 0] += 1
        #endif
    }

    private func smartFillNextCandidateCursorOffset(
        candidateSummaries: [PlaybackSmartFillCandidateSummary],
        plannerResult: PlaybackSmartFillPlannerResult,
        fallbackCount: Int
    ) -> Int {
        let selectedOffsets = plannerResult.slots.compactMap { slot in
            candidateSummaries.firstIndex { $0.reference == slot.candidateReference }
        }
        guard !selectedOffsets.isEmpty else {
            return max(1, fallbackCount)
        }

        // Only advance to the next unshown candidate, so photos in between are not skipped when lookahead picks a far
        // slot.
        let selectedOffsetSet = Set(selectedOffsets)
        guard selectedOffsetSet.contains(0) else {
            return 0
        }
        for offset in 1..<candidateSummaries.count where !selectedOffsetSet.contains(offset) {
            return offset
        }
        return min(candidateSummaries.count, max(fallbackCount, selectedOffsetSet.count))
    }

    private func smartFillCandidateSummary(for asset: Asset) -> PlaybackSmartFillCandidateSummary {
        #if DEBUG
        smartFillCandidateSummaryBuildCountForTestingStorage += 1
        #endif
        let faceRects = FaceBoxGeometry.validate(
            faces: FaceBoxGeometry.collectFaces(from: asset.people),
            asset: asset
        ).compactMap { result -> PlaybackPlanningRect? in
            guard case let .usable(normalizedRect, _) = result else { return nil }
            return PlaybackPlanningRect(
                x: Double(normalizedRect.origin.x),
                y: Double(normalizedRect.origin.y),
                width: Double(normalizedRect.width),
                height: Double(normalizedRect.height)
            )
        }

        return PlaybackSmartFillCandidateSummary(
            reference: smartFillCandidateReference(for: asset.id),
            sourceImage: PlaybackPlanningSourceImageSummary(
                assetPixelSize: PlaybackSmartFillSourceGeometry.displayPixelSize(for: asset),
                exifPixelSize: smartFillPixelSize(
                    width: asset.exifInfo?.exifImageWidth,
                    height: asset.exifInfo?.exifImageHeight
                ),
                orientation: asset.exifInfo?.orientation == nil ? "unknown" : "available"
            ),
            faceRects: faceRects,
            subjectRects: faceRects
        )
    }

    private func smartFillCandidateReference(for rawId: String) -> String {
        let digest = SHA256.hash(data: Data(rawId.utf8))
        let hashText = digest.prefix(PlaybackCandidateProgression.identifierDigestPrefixBytes)
            .map { String(format: "%02x", $0) }.joined()
        return "asset_\(hashText)"
    }

    private func smartFillPixelSize(width: Int?, height: Int?) -> PlaybackPlanningPixelSize? {
        guard let width, let height else { return nil }
        return PlaybackPlanningPixelSize(width: width, height: height)
    }

    var currentPlaybackMode: DefaultPlaybackMode {
        switch source {
        case .random:
            return .random
        case .filtered:
            return .filtered
        }
    }

    // The debug probe only checks the photo on screen, and only in soloOnly; random playback does not show Vision n=x.

    #if DEBUG
    var shouldRunDebugVisionFaceAudit: Bool {
        isSoloOnlyPlaybackSource
    }
    #endif

    // Compare normalized filter snapshots; a different order is not a change. true means the filter pool must be
    // rebuilt.

    func shouldReloadFilteredSource(for latestSelection: FilterSelection) -> Bool {
        poolLoader.shouldReloadFilteredSource(for: latestSelection)
    }

    // Whether a soloOnly person filter is present; the refill threshold must trigger earlier.

    var isSoloOnlyPlaybackSource: Bool {
        poolLoader.isSoloOnlySource
    }

    func preparePlaybackSourceForPresentation(to newSource: PlaybackSource) {
        resetPlaybackSourceState(to: newSource)
    }

    // Switch source while running and reload the first screen right away.
    func switchPlaybackSource(to newSource: PlaybackSource) async {
        resetPlaybackSourceState(to: newSource)
        await firstPreload()
    }

    private func resetPlaybackSourceState(
        to newSource: PlaybackSource, invalidationReason: PlaybackSessionInvalidationReason = .sourceChanged
    ) {
        logger.notice(
            "playback source reset from=\(self.logName(for: self.source), privacy: .public) to=\(self.logName(for: newSource), privacy: .public) oldAssetCount=\(self.assets.count, privacy: .public) oldCurrentIndex=\(self.currentIndex, privacy: .public)"
        )
        resetSmartFillStartupRuntimeEvidence()
        refillTask?.task.cancel()
        refillTask = nil
        faceBoxTopUpTask?.cancel()
        faceBoxTopUpTask = nil
        poolLoader.resetSource(to: newSource, invalidationReason: invalidationReason, update: applyPlaybackPoolUpdate)
        clearAutoPlayRecoveryMessage()
        #if DEBUG
        clearVisionFaceAuditState()
        #endif
        didFirstPreload = false
        scenePresentationEffectExecutor.cancelStartup()
    }

    private var playbackPoolSessionContext: PlaybackPoolLoader.SessionContext {
        let identity = playbackSession.currentSessionIdentity
        return PlaybackPoolLoader.SessionContext(
            playbackSessionId: identity.playbackSessionId, sceneId: identity.sceneId)
    }

    private func isCurrentPlaybackLoad(_ identity: PlaybackLoadIdentity) -> Bool {
        poolLoader.isCurrentInitialLoad(identity.value, context: playbackPoolSessionContext)
    }

    @discardableResult
    func loadAssets() async -> Bool {
        clearAutoPlayRecoveryMessage()
        poolLoader.clearEmptyMessage(update: applyPlaybackPoolUpdate)
        let request = poolLoader.beginInitialLoad(
            context: playbackPoolSessionContext, update: applyPlaybackPoolUpdate)
        // Single photo mode neither crops nor follows faces, so it does not wait for them.
        let result = await poolLoader.acquireInitial(request, needsFaceBoxes: isSmartFillPlanningEnabled)
        // Read the live engine identity after acquisition; same-generation engine replacement must reject old work.
        guard
            poolLoader.applyInitial(
                result, context: playbackPoolSessionContext, update: applyPlaybackPoolUpdate)
        else {
            return false
        }
        syncPlaybackReadbackFromSession()
        topUpFaceBoxesIfNeeded()
        return true
    }

    // Runs beside playback. A running pass also picks up photos that a refill adds meanwhile.
    private func topUpFaceBoxesIfNeeded() {
        guard isSmartFillPlanningEnabled else {
            faceBoxTopUpTask?.cancel()
            faceBoxTopUpTask = nil
            return
        }
        guard faceBoxTopUpTask == nil, poolLoader.hasFaceBoxesToLookUp else { return }
        // The task must not keep a dismissed slideshow alive, so it holds only the loader.
        faceBoxTopUpTask = Task { [weak self, poolLoader] in
            await poolLoader.topUpFaceBoxes(
                upcomingIndex: { self?.candidateProgression.currentCursorIndex ?? 0 },
                update: { self?.applyPlaybackPoolUpdate($0) })
            guard !Task.isCancelled else { return }
            self?.faceBoxTopUpTask = nil
        }
    }

    func loadMoreAssets() async {
        if let refillTask {
            await refillTask.task.value
            return
        }
        let id = UUID()
        let task = Task { await self.performRefill() }
        refillTask = (id, task)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if refillTask?.id == id {
            refillTask = nil
        }
    }

    private func performRefill() async {
        guard !Task.isCancelled else { return }
        let request = poolLoader.beginRefill(
            context: playbackPoolSessionContext, update: applyPlaybackPoolUpdate)
        defer { poolLoader.finishLoadingMore(request, update: applyPlaybackPoolUpdate) }
        #if DEBUG
        let result = await poolLoader.acquireRefill(
            request,
            sequenceEventSink: { [weak self] event in self?.logQAPlaybackSequenceEventIfNeeded(event) },
            isSequenceEvidenceEnabled: isQAPlaybackSequenceEvidenceEnabled
        )
        #else
        let result = await poolLoader.acquireRefill(request)
        #endif
        var trimReadback: PoolTrimReadback?
        poolLoader.applyRefill(
            result, context: playbackPoolSessionContext, update: applyPlaybackPoolUpdate,
            observeTrim: { observation in
                switch observation {
                case .willTrim(let source, let removeCount):
                    trimReadback = logPoolWillTrim(source: source, removeCount: removeCount)
                case .didTrim(let source, let removeCount):
                    if let trimReadback {
                        logPoolDidTrim(source: source, removeCount: removeCount, before: trimReadback)
                    }
                }
            })
        topUpFaceBoxesIfNeeded()
    }

    private struct PoolTrimReadback {
        let currentIndex: Int
        let targetIndex: Int
        let currentAssetId: String
        let targetAssetId: String
    }

    // Trim log: an unchanged currentAssetId only means the index moved back; a true repeat is when a
    // display asset shows up again.
    private func logPoolWillTrim(source: String, removeCount: Int) -> PoolTrimReadback {
        let before = PoolTrimReadback(
            currentIndex: currentIndex, targetIndex: targetIndex,
            currentAssetId: assetIdLogValue(at: currentIndex),
            targetAssetId: assetIdLogValue(at: targetIndex)
        )
        let firstRemovedAssetId = removeCount > 0 ? (assets.first?.id ?? "nil") : "nil"
        let lastRemovedAssetId =
            removeCount > 0 && removeCount <= assets.count ? assets[removeCount - 1].id : "nil"
        logger.info(
            "load more trim source=\(source, privacy: .public) removeCount=\(removeCount, privacy: .public) beforeTrimCount=\(self.assets.count, privacy: .public) maxAssetCount=\(self.maxAssetCount, privacy: .public) currentIndexBeforeTrim=\(before.currentIndex, privacy: .public) currentAssetIdBeforeTrim=\(before.currentAssetId, privacy: .private) targetIndexBeforeTrim=\(before.targetIndex, privacy: .public) targetAssetIdBeforeTrim=\(before.targetAssetId, privacy: .private) firstRemovedAssetId=\(firstRemovedAssetId, privacy: .private) lastRemovedAssetId=\(lastRemovedAssetId, privacy: .private)"
        )
        return before
    }

    private func logPoolDidTrim(source: String, removeCount: Int, before: PoolTrimReadback) {
        logger.notice(
            "load more trim adjusted source=\(source, privacy: .public) removeCount=\(removeCount, privacy: .public) currentIndexBeforeTrim=\(before.currentIndex, privacy: .public) currentIndexAfterTrim=\(self.currentIndex, privacy: .public) currentAssetIdBeforeTrim=\(before.currentAssetId, privacy: .private) currentAssetIdAfterTrim=\(self.assetIdLogValue(at: self.currentIndex), privacy: .private) targetIndexBeforeTrim=\(before.targetIndex, privacy: .public) targetIndexAfterTrim=\(self.targetIndex, privacy: .public) targetAssetIdBeforeTrim=\(before.targetAssetId, privacy: .private) targetAssetIdAfterTrim=\(self.assetIdLogValue(at: self.targetIndex), privacy: .private)"
        )
    }

    private func applyPlaybackAssets(
        _ newAssets: [Asset],
        invalidationReason: PlaybackSessionInvalidationReason
    ) {
        scenePresentationEffectExecutor.cancelSurfaceActivation()
        cancelSmartFillPreparedRingRefreshTask()
        resetScenePresentationRuntime()
        poolLoader.replaceAssets(newAssets, update: applyPlaybackPoolUpdate)
        candidateProgression.recordInitialSelection([])
        runtimeEvidenceRecorder.resetActionTimings()
        let initialSmartFillPlan = makeSmartFillScenePlan(
            startingAt: 0,
            callSite: .initialPlanning
        )
        // The repeated pending-exclusion clear is intentional; planning leaves the earlier clear unchanged.
        candidateProgression.recordInitialSelection(initialSmartFillPlan?.displayedAssetIds ?? [])
        resetCandidateCursor(nextCandidateCursorOffset: initialSmartFillPlan?.nextCandidateCursorOffset ?? 1)
        playbackSession.resetPlayback(
            with: newAssets,
            initialScene: initialSmartFillPlan?.scene,
            reason: invalidationReason
        )
        if initialSmartFillPlan != nil {
            recordSmartFillStartupRuntimePhase("firstScenePublished")
        }
        syncPlaybackReadbackFromSession()
        refreshPreparedSmartFillSceneRingIfPossible()
    }

    private func resetScenePresentationRuntime() {
        #if DEBUG
        automaticFadeMidpointPauseTask?.cancel()
        automaticFadeMidpointPauseTask = nil
        automaticFadeMidpointPauseDeadlineForTesting = nil
        #endif
        scenePresentationWakeUpScheduler.reset()
        scenePresentationEffectExecutor.resetPresentation()
        pendingAutomaticScenePlanningRequest = nil
        candidateProgression.clearLookaheadProposal()
        runtimeEvidenceRecorder.resetScenePresentation()
        publishScenePresentationChange()
    }

}

extension SlideShowViewModel {
    func firstPreload() async {
        guard !didFirstPreload else {
            logger.info("first preload skipped already completed")
            return
        }
        await scenePresentationEffectExecutor.runFirstPreload(sourceName: logName(for: source), logger: logger) {
            await self.prepareInitialAssets()
        }
    }

    func prepareInitialAssets() async {
        let loadGeneration = playbackSourceGeneration
        recordSmartFillStartupRuntimePhase("playbackEntryRequested")
        logger.info(
            "initial prepare begin source=\(self.logName(for: self.source), privacy: .public)"
        )

        let didApplyAssets = await loadAssets()
        guard didApplyAssets,
            let initialLoadIdentity = appliedInitialLoadIdentity,
            isCurrentPlaybackLoad(initialLoadIdentity)
        else {
            logger.notice(
                "initial prepare ignored stale asset result generation=\(loadGeneration, privacy: .public) currentGeneration=\(self.playbackSourceGeneration, privacy: .public)"
            )
            return
        }
        if smartFillSurface != nil,
            isSmartFillPlanningEnabled,
            !assets.isEmpty
        {
            if playbackSession.currentScene?.smartFillReadback == nil {
                _ = rebuildInitialSmartFillSceneIfPossible(invalidationReason: .poolReloaded)
            }
        }
        #if DEBUG
        clearVisionFaceAuditState()
        #endif

        if let firstScene = scene(at: 0),
            let firstAssetId = firstScene.primaryAssetId
        {
            logger.info(
                "initial first asset load begin sceneId=\(firstScene.id, privacy: .private) assetId=\(firstAssetId, privacy: .private) assetCount=\(self.assets.count, privacy: .public)"
            )
            if let completion = currentSceneDownloadCompletion {
                await completion.waitForDownloads()
            }
            guard isCurrentPlaybackLoad(initialLoadIdentity),
                scene(at: 0)?.primaryAssetId == firstAssetId
            else {
                logger.notice(
                    "initial first asset load ignored stale completion sceneId=\(firstScene.id, privacy: .private) assetId=\(firstAssetId, privacy: .private) generation=\(loadGeneration, privacy: .public) currentGeneration=\(self.playbackSourceGeneration, privacy: .public)"
                )
                return
            }
            didFirstPreload = true
            logger.info(
                "initial first asset load end sceneId=\(firstScene.id, privacy: .private) assetId=\(firstAssetId, privacy: .private) assetCount=\(self.assets.count, privacy: .public)"
            )

            startInitialBackgroundPreload(
                initialLoadIdentity: initialLoadIdentity,
                loadGeneration: loadGeneration
            )

        } else {
            logger.warning(
                "initial prepare ended empty source=\(self.logName(for: self.source), privacy: .public) currentIndex=\(self.currentIndex, privacy: .public) targetIndex=\(self.targetIndex, privacy: .public) fallbackReason=\(PlaybackSceneFallbackReason.emptyPool.rawValue, privacy: .public)"
            )
        }
    }
    private func startInitialBackgroundPreload(
        initialLoadIdentity: PlaybackLoadIdentity,
        loadGeneration: Int
    ) {
        let preloadAssets = assets
        let preloadCount = self.preloadCount
        scenePresentationEffectExecutor.startInitialBackgroundPreload {
            guard self.isCurrentPlaybackLoad(initialLoadIdentity) else {
                self.logger.notice(
                    "initial background preload skipped stale generation=\(loadGeneration, privacy: .public) currentGeneration=\(self.playbackSourceGeneration, privacy: .public)"
                )
                return
            }
            self.logger.info(
                "initial background preload begin assetCount=\(preloadAssets.count, privacy: .public) preloadCount=\(preloadCount, privacy: .public)"
            )
            #if DEBUG
            if let backgroundPreloadHookForTesting = self.backgroundPreloadHookForTesting {
                await backgroundPreloadHookForTesting(preloadAssets, 0, preloadCount)
            } else {
                #if DEBUG
                self.recordPreloadWindowLifecycleContextsForDiagnostics(
                    assets: preloadAssets,
                    currentIndex: 0,
                    preloadCount: preloadCount,
                    size: .fullsize
                )
                #endif
                await self.downloadManager.preloadPhotos(
                    assets: preloadAssets,
                    currentIndex: 0,
                    preloadCount: preloadCount,
                    size: .fullsize
                )
                guard self.isCurrentPlaybackLoad(initialLoadIdentity) else {
                    self.logger.notice(
                        "initial background preview preload skipped stale generation=\(loadGeneration, privacy: .public) currentGeneration=\(self.playbackSourceGeneration, privacy: .public)"
                    )
                    return
                }
                #if DEBUG
                self.recordPreloadWindowLifecycleContextsForDiagnostics(
                    assets: preloadAssets,
                    currentIndex: 0,
                    preloadCount: preloadCount,
                    size: .preview
                )
                #endif
                await self.downloadManager.preloadPhotos(
                    assets: preloadAssets,
                    currentIndex: 0,
                    preloadCount: preloadCount,
                    size: .preview
                )
            }
            #else
            await self.downloadManager.preloadPhotos(
                assets: preloadAssets,
                currentIndex: 0,
                preloadCount: preloadCount,
                size: .fullsize
            )
            guard self.isCurrentPlaybackLoad(initialLoadIdentity) else {
                self.logger.notice(
                    "initial background preview preload skipped stale generation=\(loadGeneration, privacy: .public) currentGeneration=\(self.playbackSourceGeneration, privacy: .public)"
                )
                return
            }
            await self.downloadManager.preloadPhotos(
                assets: preloadAssets,
                currentIndex: 0,
                preloadCount: preloadCount,
                size: .preview
            )
            #endif
            self.logger.info(
                "initial background preload end assetCount=\(preloadAssets.count, privacy: .public)"
            )
        }
    }

}

/// Owns the ordered source pool. Acquisition never commits; the facade supplies current session values on apply.
@MainActor
fileprivate final class PlaybackPoolLoader {
    struct SessionContext {
        let playbackSessionId: UUID
        let sceneId: String?
    }

    struct InitialLoadIdentity {
        fileprivate let generation: Int
        fileprivate let sourceName: String
        fileprivate let context: SessionContext
    }

    struct InitialRequest {
        fileprivate let identity: InitialLoadIdentity
        fileprivate let source: PlaybackSource
        fileprivate let targetCount: Int
    }

    struct InitialResult {
        fileprivate let request: InitialRequest
        fileprivate let outcome: Result<PlaybackPoolResolveResult, any Error>
    }

    struct RefillRequest {
        fileprivate let requestID: UUID
        fileprivate let generation: Int
        fileprivate let source: PlaybackSource
        fileprivate let playbackSessionId: UUID
        fileprivate let oldCount: Int
        fileprivate let targetCount: Int
        fileprivate let excludedAssetIds: Set<String>
    }

    struct RefillResult {
        fileprivate let request: RefillRequest
        fileprivate let outcome: Result<[Asset], any Error>
        #if DEBUG
        fileprivate var strictSoloDebugEvents: [PlaybackSequenceDebugEventInput] = []
        #endif
    }

    enum Update {
        case assets([Asset])
        case loading(Bool)
        case loadingMore(Bool)
        case emptyMessage(String?)
        case replacePool([Asset], PlaybackSessionInvalidationReason)
        case replaceInitialPool([Asset], InitialLoadIdentity)
        case startupPhase(String)
        case resumeFilteredCursor(oldCount: Int, appendedCount: Int)
        case clearPendingCursorResume(reason: String)
        case evictCachedAssets([String])
        case adjustCursorAfterTrim(Int)
        case syncReadback
        case faceBoxesAdded
        case refillFinished(source: String, addedCount: Int, dedupedCount: Int)
        #if DEBUG
        case sequenceEvent(PlaybackSequenceDebugEventInput)
        #endif
    }

    enum TrimObservation {
        case willTrim(source: String, removeCount: Int)
        case didTrim(source: String, removeCount: Int)
    }

    private enum ResolvePhase {
        case initial
        case loadMore
    }

    private static let standardPlaybackFetchAssetCount = 100
    private static let initialSoloOnlyPoolAssetCount = 12
    private static let soloOnlyRefillAssetCount = 24
    // Matches the first candidate window of the planner, so a pass covers the photos of the next scenes.
    private static let faceBoxPassAssetCount = 24
    private static let faceBoxTopUpPassDuration: Duration = .seconds(15)
    private var source: PlaybackSource
    private var generation = 0
    private var assets: [Asset] = []
    private var maximumAssetCount: Int
    private var loadMoreLoadingRequestID: UUID?
    private var lastAppliedInitialLoadIdentity: InitialLoadIdentity?
    private let resolver: PlaybackPoolResolver
    private let faceBoxService: AssetFaceBoxService
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "immichSlides", category: "Playback")

    #if DEBUG
    var loadAssetsHookForTesting: ((PlaybackSource) async throws -> [Asset])?
    var loadMoreAssetsHookForTesting: ((PlaybackSource) async throws -> [Asset])?
    #endif

    init(
        source: PlaybackSource, resolver: PlaybackPoolResolver, faceBoxService: AssetFaceBoxService,
        maximumAssetCount: Int
    ) {
        self.source = source
        self.resolver = resolver
        self.faceBoxService = faceBoxService
        self.maximumAssetCount = maximumAssetCount
    }

    var currentSource: PlaybackSource { source }
    var sourceGeneration: Int { generation }
    var appliedInitialLoadIdentity: InitialLoadIdentity? { lastAppliedInitialLoadIdentity }

    func updateMaximumAssetCount(_ count: Int) {
        maximumAssetCount = count
    }

    var isSoloOnlySource: Bool {
        guard case .filtered(let selection) = source else {
            return false
        }

        return selection.personFilters.contains { filter in
            filter.matchMode == .soloOnly
        }
    }

    func shouldReloadFilteredSource(for latestSelection: FilterSelection) -> Bool {
        guard case .filtered(let currentSelection) = source else {
            return false
        }

        return normalizedSelection(currentSelection) != normalizedSelection(latestSelection)
    }

    // Normalize filter snapshots before comparing, so array order does not trigger a false change.

    private func normalizedSelection(_ selection: FilterSelection) -> FilterSelection {
        let normalizedAlbumIDs = selection.albumIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()

        let normalizedPersonFilters = selection.personFilters
            .filter { !$0.personId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                if lhs.personId == rhs.personId {
                    return lhs.matchMode.rawValue < rhs.matchMode.rawValue
                }
                return lhs.personId < rhs.personId
            }

        let normalizedTagIDs = selection.tagIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()

        return FilterSelection(
            albumIds: normalizedAlbumIDs,
            personFilters: normalizedPersonFilters,
            tagIds: normalizedTagIDs,
            rating: selection.rating,
            isFavorite: selection.isFavorite
        )
    }

    func recordAppliedInitialLoad(_ identity: InitialLoadIdentity, context: SessionContext) {
        lastAppliedInitialLoadIdentity = InitialLoadIdentity(
            generation: identity.generation, sourceName: identity.sourceName, context: context)
    }

    // Clear the old empty state when loading starts or the source changes, so the last round's error does not linger.
    func clearEmptyMessage(update: (Update) -> Void) {
        update(.emptyMessage(nil))
    }

    func resetSource(
        to newSource: PlaybackSource, invalidationReason: PlaybackSessionInvalidationReason, update: (Update) -> Void
    ) {
        source = newSource
        generation += 1
        // Reset the index and first preload on a source change, so leftovers from the old mode are not reused.
        update(.replacePool([], invalidationReason))
        setLoading(true, update: update)
        loadMoreLoadingRequestID = nil
        setLoadingMore(false, update: update)
        clearEmptyMessage(update: update)
    }

    func replaceAssets(_ newAssets: [Asset], update: (Update) -> Void) {
        assets = newAssets
        update(.assets(assets))
    }

    #if DEBUG
    func setLoadingForTesting(_ value: Bool, update: (Update) -> Void) {
        setLoading(value, update: update)
    }

    func setLoadingMoreForTesting(_ value: Bool, update: (Update) -> Void) {
        setLoadingMore(value, update: update)
    }
    #endif

    func isCurrentInitialLoad(_ identity: InitialLoadIdentity, context: SessionContext) -> Bool {
        identity.generation == generation
            && identity.sourceName == Self.logName(for: source)
            && identity.context.playbackSessionId == context.playbackSessionId
            && identity.context.sceneId == context.sceneId
            && !Task.isCancelled
    }

    func beginInitialLoad(context: SessionContext, update: (Update) -> Void) -> InitialRequest {
        lastAppliedInitialLoadIdentity = nil
        let loadSource = source
        let identity = makeInitialLoadIdentity(
            generation: generation, source: loadSource, context: context)
        update(.startupPhase("assetPoolRequestStarted"))
        switch loadSource {
        case .random:
            setLoading(true, update: update)
            logger.info("load assets begin source=random targetCount=100")
            return InitialRequest(
                identity: identity, source: loadSource, targetCount: Self.standardPlaybackFetchAssetCount)
        case .filtered(let selection):
            setLoading(true, update: update)
            let targetCount = resolveTargetCount(for: selection, phase: .initial)
            logger.info(
                "load assets begin source=filtered targetCount=\(targetCount, privacy: .public) selection=\(Self.logSummary(for: selection), privacy: .public)"
            )
            return InitialRequest(identity: identity, source: loadSource, targetCount: targetCount)
        }
    }

    func acquireInitial(_ request: InitialRequest, needsFaceBoxes: Bool) async -> InitialResult {
        do {
            var resolution: PlaybackPoolResolveResult
            switch request.source {
            case .random:
                let loadedAssets: [Asset]
                #if DEBUG
                if let loadAssetsHookForTesting {
                    loadedAssets = try await loadAssetsHookForTesting(request.source)
                } else {
                    loadedAssets = try await ImmichAPIService.shared.getRandomAsset(
                        size: Self.standardPlaybackFetchAssetCount)
                }
                #else
                loadedAssets = try await ImmichAPIService.shared.getRandomAsset(
                    size: Self.standardPlaybackFetchAssetCount)
                #endif
                resolution = PlaybackPoolResolveResult(
                    assets: loadedAssets, emptyReason: loadedAssets.isEmpty ? .noMatchingAssets : nil)
            case .filtered(let selection):
                #if DEBUG
                if let loadAssetsHookForTesting {
                    let loadedAssets = try await loadAssetsHookForTesting(request.source)
                    resolution = PlaybackPoolResolveResult(
                        assets: loadedAssets, emptyReason: loadedAssets.isEmpty ? .noMatchingAssets : nil)
                } else {
                    resolution = try await resolver.resolveDetailed(
                        selection: selection, targetCount: request.targetCount)
                }
                #else
                resolution = try await resolver.resolveDetailed(
                    selection: selection, targetCount: request.targetCount)
                #endif
            }
            if needsFaceBoxes {
                let lookup = await faceBoxService.lookUp(
                    Array(resolution.assets.prefix(Self.faceBoxPassAssetCount)), within: faceBoxService.initialWait)
                resolution = PlaybackPoolResolveResult(
                    assets: lookup.applying(to: resolution.assets), emptyReason: resolution.emptyReason)
            }
            return InitialResult(request: request, outcome: .success(resolution))
        } catch {
            return InitialResult(request: request, outcome: .failure(error))
        }
    }

    func applyInitial(_ result: InitialResult, context: SessionContext, update: (Update) -> Void)
        -> Bool
    {
        let request = result.request
        let loadGeneration = request.identity.generation
        let sourceKind = kindName(for: request.source)
        switch result.outcome {
        case .success(let resolution):
            guard isCurrentInitialLoad(request.identity, context: context) else {
                logger.notice(
                    "load assets ignored stale result source=\(sourceKind, privacy: .public) generation=\(loadGeneration, privacy: .public) currentGeneration=\(self.generation, privacy: .public)"
                )
                return false
            }
            switch request.source {
            case .random:
                update(.startupPhase("assetPoolReady"))
                update(.replaceInitialPool(resolution.assets, request.identity))
                update(
                    .emptyMessage(
                        resolution.assets.isEmpty
                            ? Self.emptyMessage(for: resolution.emptyReason, source: request.source) : nil))
                setLoading(false, update: update)
                logger.info(
                    "load assets end source=random resultCount=\(resolution.assets.count, privacy: .public)")
            case .filtered:
                update(.startupPhase("assetPoolReady"))
                update(.replaceInitialPool(resolution.assets, request.identity))
                update(
                    .emptyMessage(
                        resolution.assets.isEmpty
                            ? Self.emptyMessage(for: resolution.emptyReason, source: request.source) : nil))
                setLoading(false, update: update)
                logger.info(
                    "load assets end source=filtered targetCount=\(request.targetCount, privacy: .public) resultCount=\(resolution.assets.count, privacy: .public)"
                )
            }
        case .failure(let error):
            let message = error.localizedDescription
            guard isCurrentInitialLoad(request.identity, context: context) else {
                logger.notice(
                    "load assets ignored stale failure source=\(sourceKind, privacy: .public) generation=\(loadGeneration, privacy: .public) currentGeneration=\(self.generation, privacy: .public) error=\(message, privacy: .private)"
                )
                return false
            }
            switch request.source {
            case .random:
                logger.error("load assets failed source=random error=\(message, privacy: .private)")
                update(
                    .emptyMessage(
                        String(localized: "Failed to load photos. Check your network or server settings.")))
                setLoading(false, update: update)
            case .filtered:
                update(.replacePool([], .poolReloaded))
                update(
                    .emptyMessage(
                        String(localized: "Failed to load photos. Check your network or server settings.")))
                logger.error(
                    "load assets failed source=filtered targetCount=\(request.targetCount, privacy: .public) error=\(message, privacy: .private)"
                )
                setLoading(false, update: update)
            }
        }
        return true
    }

    var hasFaceBoxesToLookUp: Bool { assets.contains(where: AssetFaceBoxService.needsLookup) }

    /// Adds missing face boxes to photos already in the pool, upcoming photos first. IDs and order do not change, so
    /// cursors and reservations stay valid; scenes on screen keep their own copies of the photos.
    func topUpFaceBoxes(upcomingIndex: () -> Int, update: (Update) -> Void) async {
        let topUpGeneration = generation
        var askedAssetIDs: Set<String> = []
        while true {
            let splitIndex = min(max(0, upcomingIndex()), assets.count)
            let candidates = (assets[splitIndex...] + assets[..<splitIndex])
                .filter { AssetFaceBoxService.needsLookup($0) && !askedAssetIDs.contains($0.id) }
            guard !candidates.isEmpty else { return }
            let lookup = await faceBoxService.lookUp(
                Array(candidates.prefix(Self.faceBoxPassAssetCount)), within: Self.faceBoxTopUpPassDuration)
            guard !Task.isCancelled, topUpGeneration == generation else { return }
            // An answer without a usable box changes nothing. Publishing it would replan, and in an exhausted solo-only
            // pool replanning refills, which looks up the same photo again without end.
            let filledAssets = lookup.applying(to: assets)
            if zip(assets, filledAssets).contains(where: { $0.faceBoxCount != $1.faceBoxCount }) {
                replaceAssets(filledAssets, update: update)
                update(.faceBoxesAdded)
            }
            guard !lookup.isServerUnavailable, !lookup.askedAssetIDs.isEmpty else { return }
            askedAssetIDs.formUnion(lookup.askedAssetIDs)
        }
    }

    // The refill remembers the generation it started with; old results must not be appended after a source change.
    func beginRefill(context: SessionContext, update: (Update) -> Void) -> RefillRequest {
        let loadGeneration = generation
        let loadSource = source
        let requestID = UUID()
        loadMoreLoadingRequestID = requestID
        setLoadingMore(true, update: update)
        let oldCount = assets.count
        switch loadSource {
        case .random:
            logger.info("load more begin source=random oldCount=\(oldCount, privacy: .public)")
            #if DEBUG
            update(
                .sequenceEvent(
                    .loadMoreBegin(
                        sourceSummary: Self.logName(for: loadSource), oldCount: oldCount, targetCount: nil,
                        excludedCount: oldCount)))
            #endif
            return RefillRequest(
                requestID: requestID, generation: loadGeneration, source: loadSource,
                playbackSessionId: context.playbackSessionId, oldCount: oldCount,
                targetCount: Self.standardPlaybackFetchAssetCount, excludedAssetIds: [])
        case .filtered(let selection):
            let targetCount = resolveTargetCount(for: selection, phase: .loadMore)
            let excludedAssetIds = Set(assets.map(\.id))
            logger.info(
                "load more begin source=filtered oldCount=\(oldCount, privacy: .public) targetCount=\(targetCount, privacy: .public) selection=\(Self.logSummary(for: selection), privacy: .public)"
            )
            #if DEBUG
            update(
                .sequenceEvent(
                    .loadMoreBegin(
                        sourceSummary: Self.logSummary(for: selection), oldCount: oldCount,
                        targetCount: targetCount, excludedCount: excludedAssetIds.count)))
            #endif
            return RefillRequest(
                requestID: requestID, generation: loadGeneration, source: loadSource,
                playbackSessionId: context.playbackSessionId, oldCount: oldCount, targetCount: targetCount,
                excludedAssetIds: excludedAssetIds)
        }
    }

    func acquireRefill(_ request: RefillRequest) async -> RefillResult {
        switch request.source {
        case .random:
            return await acquireRandomRefill(request)
        case .filtered(let selection):
            return await acquireFilteredRefill(request, selection: selection)
        }
    }

    #if DEBUG
    // The resolver streams these observations during acquisition; final batch events still wait for validation.
    func acquireRefill(
        _ request: RefillRequest,
        sequenceEventSink: @escaping (PlaybackSequenceDebugEventInput) -> Void,
        isSequenceEvidenceEnabled: Bool
    ) async -> RefillResult {
        switch request.source {
        case .random:
            return await acquireRandomRefill(request)
        case .filtered(let selection):
            if loadMoreAssetsHookForTesting != nil {
                return await acquireFilteredRefill(request, selection: selection)
            }
            let previousDebugEventSink = resolver.playbackSequenceDebugEventSink
            if isSequenceEvidenceEnabled {
                resolver.playbackSequenceDebugEventSink = sequenceEventSink
            }
            defer { resolver.playbackSequenceDebugEventSink = previousDebugEventSink }
            return await acquireFilteredRefill(request, selection: selection)
        }
    }
    #endif

    private func acquireRandomRefill(_ request: RefillRequest) async -> RefillResult {
        do {
            let loadedAssets: [Asset]
            #if DEBUG
            if let loadMoreAssetsHookForTesting {
                loadedAssets = try await loadMoreAssetsHookForTesting(request.source)
            } else {
                loadedAssets = try await ImmichAPIService.shared.getRandomAsset(
                    size: Self.standardPlaybackFetchAssetCount)
            }
            #else
            loadedAssets = try await ImmichAPIService.shared.getRandomAsset(
                size: Self.standardPlaybackFetchAssetCount)
            #endif
            return RefillResult(request: request, outcome: .success(loadedAssets))
        } catch {
            return RefillResult(request: request, outcome: .failure(error))
        }
    }

    private func acquireFilteredRefill(_ request: RefillRequest, selection: FilterSelection) async
        -> RefillResult
    {
        do {
            let loadedAssets: [Asset]
            #if DEBUG
            let strictSoloDebugEvents: [PlaybackSequenceDebugEventInput]
            if let loadMoreAssetsHookForTesting {
                loadedAssets = try await loadMoreAssetsHookForTesting(request.source)
                strictSoloDebugEvents = []
            } else {
                loadedAssets = try await resolver.resolve(
                    selection: selection, targetCount: request.targetCount,
                    excludingAssetIds: request.excludedAssetIds)
                strictSoloDebugEvents = resolver.strictSoloDebugEventsForTesting
            }
            var result = RefillResult(request: request, outcome: .success(loadedAssets))
            result.strictSoloDebugEvents = strictSoloDebugEvents
            return result
            #else
            loadedAssets = try await resolver.resolve(
                selection: selection, targetCount: request.targetCount,
                excludingAssetIds: request.excludedAssetIds)
            return RefillResult(request: request, outcome: .success(loadedAssets))
            #endif
        } catch {
            return RefillResult(request: request, outcome: .failure(error))
        }
    }

    func applyRefill(
        _ result: RefillResult, context: SessionContext,
        update: (Update) -> Void,
        observeTrim: (TrimObservation) -> Void
    ) {
        switch result.request.source {
        case .random:
            applyRandomRefill(
                result, context: context, update: update, observeTrim: observeTrim)
        case .filtered(let selection):
            applyFilteredRefill(
                result, selection: selection, context: context,
                update: update, observeTrim: observeTrim)
        }
    }

    private func applyRandomRefill(
        _ result: RefillResult, context: SessionContext,
        update: (Update) -> Void,
        observeTrim: (TrimObservation) -> Void
    ) {
        let request = result.request
        switch result.outcome {
        case .success(let loadedAssets):
            guard isCurrentRefill(request, context: context) else {
                logger.notice(
                    "load more ignored stale result source=random generation=\(request.generation, privacy: .public) currentGeneration=\(self.generation, privacy: .public)"
                )
                return
            }
            let unseenAssets = assetsUnseenInCurrentPool(loadedAssets)
            let refillUpdate = appendRefillAssets(
                unseenAssets, returnedCount: loadedAssets.count, request: request,
                update: update, observeTrim: observeTrim)
            finishLoadingMore(request, update: update)
            #if DEBUG
            update(
                .sequenceEvent(
                    .loadMoreResult(
                        sourceSummary: Self.logName(for: request.source), oldCount: request.oldCount,
                        targetCount: nil, returnedCount: loadedAssets.count, unseenCount: unseenAssets.count,
                        dedupedCount: loadedAssets.count - unseenAssets.count, finalCount: assets.count)))
            #endif
            update(refillUpdate)
        case .failure(let error):
            let message = error.localizedDescription
            guard isCurrentRefill(request, context: context) else {
                logger.notice(
                    "load more ignored stale failure source=random generation=\(request.generation, privacy: .public) currentGeneration=\(self.generation, privacy: .public) error=\(message, privacy: .private)"
                )
                return
            }
            #if DEBUG
            update(
                .sequenceEvent(
                    .loadMoreFailure(
                        sourceSummary: Self.logName(for: request.source), oldCount: request.oldCount,
                        targetCount: nil, errorKind: loadMoreErrorKind(error))))
            #endif
            logger.error(
                "load more failed source=random oldCount=\(request.oldCount, privacy: .public) error=\(message, privacy: .private)"
            )
            finishLoadingMore(request, update: update)
        }
    }

    private func applyFilteredRefill(
        _ result: RefillResult, selection: FilterSelection, context: SessionContext,
        update: (Update) -> Void,
        observeTrim: (TrimObservation) -> Void
    ) {
        let request = result.request
        switch result.outcome {
        case .success(let loadedAssets):
            guard isCurrentRefill(request, context: context) else {
                logger.notice(
                    "load more ignored stale result source=filtered generation=\(request.generation, privacy: .public) currentGeneration=\(self.generation, privacy: .public)"
                )
                return
            }
            #if DEBUG
            for event in result.strictSoloDebugEvents {
                update(.sequenceEvent(event))
            }
            #endif
            let unseenAssets = assetsUnseenInCurrentPool(loadedAssets)
            if unseenAssets.isEmpty {
                logger.notice(
                    "load more saturated source=filtered returnedCount=\(loadedAssets.count, privacy: .public) oldCount=\(request.oldCount, privacy: .public) targetCount=\(request.targetCount, privacy: .public) selection=\(Self.logSummary(for: selection), privacy: .public)"
                )
                #if DEBUG
                update(
                    .sequenceEvent(
                        .loadMoreSaturated(
                            sourceSummary: Self.logSummary(for: selection), oldCount: request.oldCount,
                            targetCount: request.targetCount, returnedCount: loadedAssets.count,
                            unseenCount: unseenAssets.count)))
                #endif
            }
            let refillUpdate = appendRefillAssets(
                unseenAssets, returnedCount: loadedAssets.count, request: request,
                update: update, observeTrim: observeTrim)
            finishLoadingMore(request, update: update)
            #if DEBUG
            update(
                .sequenceEvent(
                    .loadMoreResult(
                        sourceSummary: Self.logSummary(for: selection), oldCount: request.oldCount,
                        targetCount: request.targetCount, returnedCount: loadedAssets.count,
                        unseenCount: unseenAssets.count,
                        dedupedCount: loadedAssets.count - unseenAssets.count, finalCount: assets.count)))
            #endif
            update(refillUpdate)
        case .failure(let error):
            let message = error.localizedDescription
            guard isCurrentRefill(request, context: context) else {
                logger.notice(
                    "load more ignored stale failure source=filtered generation=\(request.generation, privacy: .public) currentGeneration=\(self.generation, privacy: .public) error=\(message, privacy: .private)"
                )
                return
            }
            #if DEBUG
            update(
                .sequenceEvent(
                    .loadMoreFailure(
                        sourceSummary: Self.logSummary(for: selection), oldCount: request.oldCount,
                        targetCount: request.targetCount, errorKind: loadMoreErrorKind(error))))
            #endif
            logger.error(
                "load more failed source=filtered oldCount=\(request.oldCount, privacy: .public) targetCount=\(request.targetCount, privacy: .public) error=\(message, privacy: .private)"
            )
            update(.clearPendingCursorResume(reason: loadMoreErrorKind(error)))
            finishLoadingMore(request, update: update)
        }
    }

    // Publish each mutation synchronously; the completion update stays after loading and evidence writes.
    private func appendRefillAssets(
        _ unseenAssets: [Asset], returnedCount: Int, request: RefillRequest,
        update: (Update) -> Void,
        observeTrim: (TrimObservation) -> Void
    ) -> Update {
        let sourceName = kindName(for: request.source)
        assets.append(contentsOf: unseenAssets)
        update(.assets(assets))
        if case .filtered = request.source {
            update(.resumeFilteredCursor(oldCount: request.oldCount, appendedCount: unseenAssets.count))
        }
        if !assets.isEmpty {
            update(.emptyMessage(nil))
        }
        if assets.count >= maximumAssetCount {
            let removeCount = assets.count - maximumAssetCount
            observeTrim(.willTrim(source: sourceName, removeCount: removeCount))
            let idsToRemove = assets.prefix(removeCount).map { $0.id }
            update(.evictCachedAssets(idsToRemove))
            assets.removeFirst(removeCount)
            update(.assets(assets))
            update(.adjustCursorAfterTrim(removeCount))
            // After trimming the queue head, move the index back so currentIndex is not in the removed range.
            update(.syncReadback)
            observeTrim(.didTrim(source: sourceName, removeCount: removeCount))
        }
        return .refillFinished(
            source: sourceName, addedCount: unseenAssets.count,
            dedupedCount: returnedCount - unseenAssets.count)
    }

    func finishLoadingMore(_ request: RefillRequest, update: (Update) -> Void) {
        // Cleanup ownership is independent of result freshness, including task cancellation.
        guard loadMoreLoadingRequestID == request.requestID else { return }
        setLoadingMore(false, update: update)
    }

    // The refill follows the session, not the current sceneId.
    private func isCurrentRefill(_ request: RefillRequest, context: SessionContext) -> Bool {
        request.generation == generation
            && Self.logName(for: request.source) == Self.logName(for: source)
            && request.playbackSessionId == context.playbackSessionId
            && !Task.isCancelled
    }

    // If the generation does not match, drop the old task; it must not write into the new playback source.
    private func makeInitialLoadIdentity(
        generation: Int, source: PlaybackSource, context: SessionContext
    ) -> InitialLoadIdentity {
        InitialLoadIdentity(
            generation: generation, sourceName: Self.logName(for: source), context: context)
    }

    private func assetsUnseenInCurrentPool(_ incomingAssets: [Asset]) -> [Asset] {
        var seenAssetIds = Set(assets.map(\.id))
        return incomingAssets.filter { asset in
            seenAssetIds.insert(asset.id).inserted
        }
    }

    private func setLoading(_ value: Bool, update: (Update) -> Void) {
        update(.loading(value))
    }

    private func setLoadingMore(_ value: Bool, update: (Update) -> Void) {
        update(.loadingMore(value))
    }

    private func loadMoreErrorKind(_ error: any Error) -> String {
        if error is CancellationError {
            return "cancelled"
        }
        return "failure"
    }

    private func kindName(for source: PlaybackSource) -> String {
        switch source {
        case .random: return "random"
        case .filtered: return "filtered"
        }
    }

    // soloOnly starts with a small pool and refills in the background; fetching 100 up front slows startup and fills
    // the cache.
    private func resolveTargetCount(
        for selection: FilterSelection,
        phase: ResolvePhase
    ) -> Int {
        let containsSoloOnly = selection.personFilters.contains { filter in
            filter.matchMode == .soloOnly
        }

        guard containsSoloOnly else {
            return Self.standardPlaybackFetchAssetCount
        }

        switch phase {
        case .initial:
            return Self.initialSoloOnlyPoolAssetCount
        case .loadMore:
            return Self.soloOnlyRefillAssetCount
        }
    }

    static func logName(for source: PlaybackSource) -> String {
        switch source {
        case .random:
            return "random"
        case .filtered(let selection):
            return "filtered(\(logSummary(for: selection)))"
        }
    }

    static func logSummary(for selection: FilterSelection) -> String {
        let soloCount = selection.personFilters.filter { $0.matchMode == .soloOnly }.count
        let normalCount = selection.personFilters.filter { $0.matchMode == .normal }.count
        return
            "albums=\(selection.albumIds.count),people=\(selection.personFilters.count),solo=\(soloCount),normal=\(normalCount),tags=\(selection.tagIds.count),rating=\(selection.rating == nil ? "nil" : "set"),favorite=\(selection.isFavorite == nil ? "nil" : "set")"
    }

    static func emptyMessage(
        for reason: PlaybackPoolEmptyReason?,
        source: PlaybackSource
    ) -> String {
        let resolvedReason = reason ?? .noMatchingAssets

        switch resolvedReason {
        case .invalidTargetCount:
            return String(localized: "The playback pool request size is invalid. Please try again later.")
        case .noActiveRules:
            return String(localized: "No filters are selected yet. Choose an album or person first.")
        case .strictSoloVisionUnavailable:
            return String(
                localized:
                    "Strict solo detection is not available right now. This device cannot complete local face detection. Try on a real device, or use normal person filtering for now."
            )
        case .noMatchingAssets:
            switch source {
            case .random:
                return String(
                    localized:
                        "Immich did not return any playable photos. Check your server library or network connection.")
            case .filtered:
                return String(localized: "No playable photos match the current filters. Try another album or person.")
            }
        }
    }
}

extension MotionPlatform {
    init(smartFillSurfaceProfile profile: PlaybackSmartFillSurfaceProfile) {
        switch profile {
        case .iPhone:
            self = .iOS
        case .iPad:
            self = .iPadOS
        case .appleTV:
            self = .tvOS
        }
    }
}
