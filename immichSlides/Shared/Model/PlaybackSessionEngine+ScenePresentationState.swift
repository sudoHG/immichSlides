import Foundation

private extension PlaybackSessionEngine.TargetAttemptRecord {
    func matches(_ identity: PlaybackSessionEngine.ScenePresentationIdentity) -> Bool {
        generation == identity.generation && privateIdentifier == identity.privateIdentifier
    }
}

extension PlaybackSessionEngine {
    private enum ScenePresentationWakeUpPurpose: Equatable, Sendable {
        case stableDeadline
        case graceDeadline
        case transitionCompletion
    }

    private struct ScenePresentationScheduledWakeUp: Equatable, Sendable {
        let generation: UUID
        let purpose: ScenePresentationWakeUpPurpose
        let deadline: TimeInterval
    }

    private struct ScenePresentationSuspendedWakeUp: Equatable, Sendable {
        let generation: UUID
        let purpose: ScenePresentationWakeUpPurpose
        let remaining: TimeInterval
    }

    private enum ScenePresentationTransitionKind: Equatable, Sendable {
        case readyPhoto
        case loading
    }

    /// The only presentation owner on the product path; callers can only send events and run the returned effects.
    struct ScenePresentationState: Equatable, Sendable {
        private(set) var underlyingPhase: ScenePresentationPhase
        private(set) var currentTarget: ScenePresentationTarget?
        private(set) var pendingTarget: ScenePresentationTarget?
        private(set) var history: [ScenePresentationIdentity]
        private(set) var suspensionReasons: Set<ScenePresentationSuspensionReason>
        private(set) var isReduceMotionEnabled: Bool
        private(set) var nextConfiguredInterval: TimeInterval
        private(set) var diagnostics: [String]

        private var layerTimeline: ScenePresentationLayerTimeline
        private var attemptLedger: ScenePresentationAttemptLedger
        private var stableVisibleClock: SceneActiveTimeClock?
        private(set) var graceDeadline: TimeInterval?
        private var isTransitionCompletionPending = false
        private var transitionKind: ScenePresentationTransitionKind?
        private var scheduledWakeUp: ScenePresentationScheduledWakeUp?
        private var suspendedWakeUp: ScenePresentationSuspendedWakeUp?
        private var outstandingPlanningRequest: ScenePresentationPlanningRequest?
        private var planningRequestSequence: UInt64 = 0
        /// Short manual crossfade window while paused; does not restart in-scene motion.
        private var isManualNavigationWhilePaused = false
        /// After manual navigation while paused, keep in-scene motion progress at 0 until the user resumes autoplay.
        private var isCurrentSceneManualStatic = false
        /// Previous on an unseen manual target must restore the same seen presentation, not re-request the old scene
        /// and flash Loading.

        private struct ManualPendingPresentationRestore: Equatable, Sendable {
            private var underlyingPhase: ScenePresentationPhase
            let currentTarget: ScenePresentationTarget?
            private(set) var pendingTarget: ScenePresentationTarget?
            private var targetReadiness: [ScenePresentationIdentity: ScenePresentationTargetReadiness]
            private var layerTimeline: ScenePresentationLayerTimeline
            private var stableVisibleClock: SceneActiveTimeClock?
            private var graceDeadline: TimeInterval?
            private var isTransitionCompletionPending: Bool
            private var transitionKind: ScenePresentationTransitionKind?
            private var wakeUp: ScenePresentationSuspendedWakeUp?
            private let isManualNavigationWhilePaused: Bool
            private var isCurrentSceneManualStatic: Bool
            /// A settled photo stays live on screen while the manual target loads, so cancelling continues from it.
            private var shouldKeepHeldPhotoLive: Bool

            init(capturing state: ScenePresentationState, at time: TimeInterval) {
                var stableVisibleClock = state.stableVisibleClock
                stableVisibleClock?.suspend(at: time)
                self.init(
                    underlyingPhase: state.underlyingPhase,
                    currentTarget: state.currentTarget,
                    pendingTarget: state.pendingTarget,
                    targetReadiness: state.targetReadiness,
                    layerTimeline: state.layerTimeline.frozen(at: time),
                    stableVisibleClock: stableVisibleClock,
                    graceDeadline: state.graceDeadline,
                    isTransitionCompletionPending: state.isTransitionCompletionPending,
                    transitionKind: state.transitionKind,
                    wakeUp: state.scheduledWakeUp.map {
                        ScenePresentationSuspendedWakeUp(
                            generation: $0.generation, purpose: $0.purpose, remaining: max(0, $0.deadline - time)
                        )
                    } ?? state.suspendedWakeUp,
                    isManualNavigationWhilePaused: state.isManualNavigationWhilePaused,
                    isCurrentSceneManualStatic: state.isCurrentSceneManualStatic,
                    shouldKeepHeldPhotoLive: state.layerTimeline.hasOnlyStableVisibleLayers(at: time)
                )
            }

            private init(
                underlyingPhase: ScenePresentationPhase,
                currentTarget: ScenePresentationTarget?,
                pendingTarget: ScenePresentationTarget?,
                targetReadiness: [ScenePresentationIdentity: ScenePresentationTargetReadiness],
                layerTimeline: ScenePresentationLayerTimeline,
                stableVisibleClock: SceneActiveTimeClock?,
                graceDeadline: TimeInterval?,
                isTransitionCompletionPending: Bool,
                transitionKind: ScenePresentationTransitionKind?,
                wakeUp: ScenePresentationSuspendedWakeUp?,
                isManualNavigationWhilePaused: Bool,
                isCurrentSceneManualStatic: Bool,
                shouldKeepHeldPhotoLive: Bool
            ) {
                self.underlyingPhase = underlyingPhase
                self.currentTarget = currentTarget
                self.pendingTarget = pendingTarget
                self.targetReadiness = targetReadiness
                self.layerTimeline = layerTimeline
                self.stableVisibleClock = stableVisibleClock
                self.graceDeadline = graceDeadline
                self.isTransitionCompletionPending = isTransitionCompletionPending
                self.transitionKind = transitionKind
                self.wakeUp = wakeUp
                self.isManualNavigationWhilePaused = isManualNavigationWhilePaused
                self.isCurrentSceneManualStatic = isCurrentSceneManualStatic
                self.shouldKeepHeldPhotoLive = shouldKeepHeldPhotoLive
            }

            enum Continuation {
                case liveHeldPhoto(ScenePresentationSuspendedWakeUp?)
                case frozenPresentation(ScenePresentationSuspendedWakeUp?)
            }

            /// Apply only the rollback subset; attempts, suspension, Reduce Motion and planning demand stay live.
            func apply(
                to state: inout ScenePresentationState,
                cancelling identity: ScenePresentationIdentity,
                at time: TimeInterval
            ) -> Continuation {
                state.underlyingPhase = underlyingPhase
                state.currentTarget = currentTarget
                state.pendingTarget = pendingTarget
                state.attemptLedger.restoreReadiness(targetReadiness)
                if shouldKeepHeldPhotoLive {
                    let restartingIdentity = pendingTarget.flatMap { target in
                        targetReadiness[target.identity] == .pending ? target.identity : nil
                    }
                    state.layerTimeline.continueHeldLayers(
                        from: layerTimeline, cancelling: identity, restarting: restartingIdentity, at: time
                    )
                    // A manual static photo that started moving during the hold is an ordinary scene again.
                    state.isCurrentSceneManualStatic =
                        isCurrentSceneManualStatic && !state.suspensionReasons.isEmpty
                        && (state.stableVisibleClock?.activeTime(at: time) ?? 0) == 0
                } else {
                    state.layerTimeline = layerTimeline
                    state.layerTimeline.reconcileReduceMotion(
                        state.isReduceMotionEnabled, at: time, canResumeUnseenMotion: false
                    )
                    state.stableVisibleClock = stableVisibleClock
                    state.isCurrentSceneManualStatic = isCurrentSceneManualStatic
                }
                state.graceDeadline = graceDeadline
                state.isTransitionCompletionPending = isTransitionCompletionPending
                state.transitionKind = transitionKind
                state.scheduledWakeUp = nil
                state.suspendedWakeUp = nil
                state.isManualNavigationWhilePaused = isManualNavigationWhilePaused
                state.manualPendingPresentationRestore = nil
                return shouldKeepHeldPhotoLive ? .liveHeldPhoto(wakeUp) : .frozenPresentation(wakeUp)
            }

            mutating func reconcileReduceMotion(_ isEnabled: Bool, at time: TimeInterval) {
                layerTimeline.reconcileReduceMotion(isEnabled, at: time, canResumeUnseenMotion: false)
            }

            /// Resolves a transition interrupted by a manual press. The photo the transition was heading to comes back up to
            /// full opacity if the user has already seen it, otherwise the photo that was fading out does; any other visible
            /// layer fades out behind it with the short manual pacing, so the screen never drops. Motion keeps running unless
            /// playback is suspended. The returned restore lets Previous continue from this picture rather than the dim frame.
            func raisedForHold(
                history: [ScenePresentationIdentity],
                latestSource: (ScenePresentationIdentity) -> ScenePresentationRequestSource?,
                shouldResumeMotion: Bool,
                at time: TimeInterval
            ) -> (timeline: ScenePresentationLayerTimeline, restore: Self)? {
                guard !shouldKeepHeldPhotoLive else { return nil }
                let transitionTarget = pendingTarget ?? currentTarget
                let capturedLayers = layerTimeline.renderLayers(at: time)
                let visibleLayers = capturedLayers.filter { $0.opacity > 0 }
                let seenTargetLayer = transitionTarget.flatMap { target in
                    history.contains(target.identity) ? visibleLayers.first { $0.identity == target.identity } : nil
                }
                guard
                    let heldIdentity = seenTargetLayer?.identity
                        ?? (visibleLayers.last { $0.role == .outgoing } ?? capturedLayers.last { $0.role == .outgoing })?
                        .identity
                else {
                    return nil
                }
                let raisedTimeline = layerTimeline.raisedForHold(
                    identity: heldIdentity,
                    pacing: .manualReady,
                    shouldResumeMotion: shouldResumeMotion,
                    at: time
                )
                let restore: ManualPendingPresentationRestore
                if let seenTargetLayer, let transitionTarget, seenTargetLayer.identity == transitionTarget.identity {
                    restore = resolved(
                        underlyingPhase: .transition,
                        transitionKind: .readyPhoto,
                        pendingTarget: transitionTarget,
                        targetReadiness: targetReadiness.merging([transitionTarget.identity: .ready]) { $1 },
                        wakeUp: nil
                    )
                } else {
                    var readiness = targetReadiness
                    if let transitionTarget {
                        readiness[transitionTarget.identity] = .pending
                    }
                    restore = resolved(
                        underlyingPhase: .grace,
                        transitionKind: nil,
                        pendingTarget: transitionTarget,
                        targetReadiness: readiness,
                        // Only an automatic target falls back to loading after grace; a manual one is waited for.
                        wakeUp: transitionTarget.flatMap { target in
                            latestSource(target.identity)?.isManual == true
                                ? nil
                                : ScenePresentationSuspendedWakeUp(
                                    generation: target.identity.generation,
                                    purpose: .graceDeadline,
                                    remaining: target.lifecycle.graceDuration
                                )
                        }
                    )
                }
                return (raisedTimeline, restore)
            }

            /// The state Previous returns to after an interrupted transition was raised: it continues from the live picture.
            private func resolved(
                underlyingPhase: ScenePresentationPhase,
                transitionKind: ScenePresentationTransitionKind?,
                pendingTarget: ScenePresentationTarget?,
                targetReadiness: [ScenePresentationIdentity: ScenePresentationTargetReadiness],
                wakeUp: ScenePresentationSuspendedWakeUp?
            ) -> Self {
                Self(
                    underlyingPhase: underlyingPhase,
                    currentTarget: currentTarget,
                    pendingTarget: pendingTarget,
                    targetReadiness: targetReadiness,
                    layerTimeline: ScenePresentationLayerTimeline(),
                    stableVisibleClock: nil,
                    graceDeadline: nil,
                    isTransitionCompletionPending: false,
                    transitionKind: transitionKind,
                    wakeUp: wakeUp,
                    isManualNavigationWhilePaused: isManualNavigationWhilePaused,
                    isCurrentSceneManualStatic: false,
                    shouldKeepHeldPhotoLive: true
                )
            }
        }

        private var manualPendingPresentationRestore: ManualPendingPresentationRestore?

        #if DEBUG
        var lifecycleTimelineRaisedIdentityForTesting: ScenePresentationIdentity? {
            layerTimeline.lifecycleTimelineRaisedIdentityForTesting
        }

        var automaticFadeMidpointForTesting: TimeInterval? {
            guard suspensionReasons.isEmpty, underlyingPhase == .transition,
                let pendingTarget, attemptLedger.latestSource(for: pendingTarget.identity) == .automatic,
                let scheduledWakeUp, scheduledWakeUp.purpose == .transitionCompletion
            else { return nil }
            let pacing = ScenePresentationPacingPolicy.automatic
            return scheduledWakeUp.deadline - pacing.completionDuration + pacing.outgoingFadeDuration / 2
        }
        #endif

        /// If the pause came before a layer was built, the new layer also inherits the freeze; a SmartFill that becomes
        /// Ready later must not run its own clock in the background.

        private var shouldFreezeNewLayersForCurrentSuspension: Bool {
            !suspensionReasons.isEmpty && (!isManualNavigationWhilePaused || suspensionReasons.contains(.background))
        }

        init(
            nextConfiguredInterval: TimeInterval = SceneLifecycleContract.minimumInterval,
            isReduceMotionEnabled: Bool = false
        ) {
            underlyingPhase = .empty
            currentTarget = nil
            pendingTarget = nil
            history = []
            suspensionReasons = []
            self.isReduceMotionEnabled = isReduceMotionEnabled
            self.nextConfiguredInterval = SceneLifecycleContract.normalizedInterval(nextConfiguredInterval)
            diagnostics = []
            layerTimeline = ScenePresentationLayerTimeline()
            attemptLedger = ScenePresentationAttemptLedger()
            stableVisibleClock = nil
            graceDeadline = nil
            transitionKind = nil
            scheduledWakeUp = nil
            suspendedWakeUp = nil
        }

        var phase: ScenePresentationPhase {
            suspensionReasons.isEmpty ? underlyingPhase : .paused
        }

        var targetReadiness: [ScenePresentationIdentity: ScenePresentationTargetReadiness] { attemptLedger.readiness }

        var attemptRecords: [TargetAttemptRecord] { attemptLedger.records }

        var attemptSummary: TargetAttemptSummary { attemptLedger.summary }

        var hasUnseenManualPendingPresentation: Bool {
            guard manualPendingPresentationRestore != nil,
                let pendingTarget,
                !history.contains(pendingTarget.identity)
            else {
                return false
            }
            return attemptLedger.latestSource(for: pendingTarget.identity)?.isManual == true
        }

        /// When a manual pending target covers an automatic one, the caller must keep the automatic target's mapping
        /// for now, so the original load can be re-sent after a cancel.

        var manualPendingRestorePendingTarget: ScenePresentationTarget? {
            manualPendingPresentationRestore?.pendingTarget
        }

        /// When an unseen manual pending target is cancelled, the seen scene is still the current index; the mapping
        /// stays until the automatic target actually shows its first frame.

        var manualPendingRestoreCurrentTarget: ScenePresentationTarget? {
            manualPendingPresentationRestore?.currentTarget
        }

        /// Synchronous, pure-value, exhaustive reducer; invalid events append diagnostics and produce no effects.
        @discardableResult
        mutating func reduce(
            _ event: ScenePresentationEvent,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            switch event {
            case let .start(target, readiness):
                guard underlyingPhase == .empty else {
                    return reject("start-not-empty")
                }
                register(target: target, readiness: readiness, source: .automatic, at: time)
                if readiness == .ready {
                    return beginIncomingFromLoading(target: target, source: .automatic, at: time)
                }
                underlyingPhase = .loading
                return [
                    .restartPreparation(effectRequest(for: target, source: .automatic)),
                    .download(effectRequest(for: target, source: .automatic))
                ]

            case let .request(target, source, readiness):
                return request(target: target, source: source, readiness: readiness, at: time)

            case .cancelUnseenManualPendingPresentation:
                return cancelUnseenManualPendingPresentation(at: time)

            case let .stableDeadlineReached(target, readiness):
                guard underlyingPhase == .stablePhoto, suspensionReasons.isEmpty else {
                    return reject("deadline-not-stable")
                }
                register(target: target, readiness: readiness, source: .automatic, at: time)
                if readiness == .ready {
                    return beginTransition(to: target, source: .automatic, at: time)
                }
                pendingTarget = target
                underlyingPhase = .grace
                let deadline = time + (currentTarget?.lifecycle.graceDuration ?? target.lifecycle.graceDuration)
                graceDeadline = deadline
                return [.download(effectRequest(for: target, source: .automatic))]
                    + scheduleWakeUp(
                        generation: target.identity.generation,
                        purpose: .graceDeadline,
                        deadline: deadline,
                        at: time
                    )

            case let .targetReady(identity):
                return receiveReady(identity: identity, at: time)

            case let .targetFailed(identity):
                return receiveFailure(identity: identity, at: time)

            case .graceExpired:
                guard underlyingPhase == .grace,
                    suspensionReasons.isEmpty,
                    let pendingTarget
                else {
                    return reject("grace-not-active")
                }
                if targetReadiness[pendingTarget.identity] == .ready {
                    return beginTransition(
                        to: pendingTarget,
                        source: attemptLedger.latestSource(for: pendingTarget.identity) ?? .automatic,
                        at: time
                    )
                } else {
                    return beginLoadingTransition(to: pendingTarget, source: .automatic, at: time)
                }

            case .transitionCompleted:
                guard suspensionReasons.isEmpty || (isManualNavigationWhilePaused && suspensionReasons == [.userPaused])
                else {
                    isTransitionCompletionPending = true
                    return []
                }
                return completeTransition(at: time)

            case let .wakeUp(generation, deadline):
                guard
                    (suspensionReasons.isEmpty
                        || (isManualNavigationWhilePaused && suspensionReasons == [.userPaused])),
                    let wakeUp = scheduledWakeUp,
                    wakeUp.generation == generation,
                    wakeUp.deadline == deadline
                else {
                    return reject("stale-wake-up")
                }
                scheduledWakeUp = nil
                switch wakeUp.purpose {
                case .stableDeadline:
                    guard underlyingPhase == .stablePhoto,
                        let currentTarget
                    else {
                        return reject("stable-wake-not-stable")
                    }
                    return [planningEffect(for: currentTarget, purpose: .nextAutomaticTarget)]
                case .graceDeadline:
                    return reduce(.graceExpired, at: time)
                case .transitionCompletion:
                    return reduce(.transitionCompleted, at: time)
                }

            case let .incomingBecameVisible(identity):
                guard
                    layerTimeline.canBecomeVisible(identity, at: time)
                else {
                    return reject("incoming-not-visible")
                }
                if !history.contains(identity) {
                    history.append(identity)
                }
                return []

            case let .suspend(reason):
                return suspend(reason: reason, at: time)

            case let .resume(reason):
                return resume(reason: reason, at: time)

            case let .reduceMotionChanged(isEnabled):
                updateReduceMotion(isEnabled, at: time)
                return []

            case let .intervalTemplateChanged(interval):
                nextConfiguredInterval = SceneLifecycleContract.normalizedInterval(interval)
                return []

            case let .loadMoreNeeded(generation):
                guard let target = pendingTarget ?? currentTarget,
                    target.identity.generation == generation
                else {
                    return reject("stale-load-more")
                }
                return [.loadMore(generation: generation)]

            case .sourceExhausted:
                let noVisibleLayers = !layerTimeline.hasVisibleLayers(at: time)
                let allKnownTargetsFailed =
                    !targetReadiness.isEmpty && targetReadiness.values.allSatisfy { $0 == .failed }
                guard noVisibleLayers,
                    pendingTarget == nil || allKnownTargetsFailed
                else {
                    return reject("source-not-exhausted")
                }
                underlyingPhase = .sourceError
                return []

            case let .effectResult(result):
                switch result {
                case let .planningCompleted(request):
                    guard isPlanningRequestApplicable(request) else {
                        return []
                    }
                    return [.plan(request)]
                case let .ready(identity):
                    return receiveReady(identity: identity, at: time)
                case let .failed(identity):
                    return receiveFailure(identity: identity, at: time)
                case let .sourceExhausted(generation):
                    guard
                        generation == pendingTarget?.identity.generation
                            || generation == currentTarget?.identity.generation
                    else {
                        return reject("stale-source-exhausted")
                    }
                    return reduce(.sourceExhausted, at: time)
                case let .cancelled(identity):
                    attemptLedger.cancelAttempt(identity: identity)
                    return []
                }
            }
        }

        func renderSnapshot(at time: TimeInterval) -> SceneRenderSnapshot {
            let renderLayers = layerTimeline.renderLayers(at: time)
            return SceneRenderSnapshot(
                phase: phase,
                underlyingPhase: underlyingPhase,
                layers: renderLayers,
                currentTarget: currentTarget,
                frozenInterval: currentTarget?.lifecycle.frozenInterval,
                activeTime: stableVisibleClock?.activeTime(at: time) ?? 0,
                suspensionReasons: suspensionReasons,
                isReduceMotionEnabled: isReduceMotionEnabled,
                isPendingTargetReady: pendingTarget.flatMap { targetReadiness[$0.identity] } == .ready
            )
        }

        private mutating func request(
            target: ScenePresentationTarget,
            source: ScenePresentationRequestSource,
            readiness: ScenePresentationTargetReadiness,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            guard underlyingPhase != .sourceError else {
                return reject("request-after-source-error")
            }
            let canNavigateManuallyWhilePaused = source.isManual && suspensionReasons == [.userPaused]
            let previousTarget = pendingTarget
            var cancellationEffects: [ScenePresentationEffect] = []
            let hadPresentedLayer = layerTimeline.hasVisibleLayers(at: time)
            // A photo that just faded out of an automatic transition can still be brought back for a manual hold.
            let canHoldPresentation = hadPresentedLayer || (source.isManual && layerTimeline.hasOutgoingLayers)
            // Replacing a held manual target keeps the first capture: Previous must return to the last seen scene.
            let isReplacingHeldManualTarget = hasUnseenManualPendingPresentation
            let manualPendingRestore =
                source.isManual && readiness == .pending && canHoldPresentation && !isReplacingHeldManualTarget
                ? ManualPendingPresentationRestore(capturing: self, at: time)
                : nil
            if canNavigateManuallyWhilePaused {
                beginManualNavigationWhilePaused()
            }
            // A hold keeps its short fades running: freezing them would leave a photo half faded behind the held one.
            if !(isReplacingHeldManualTarget && underlyingPhase == .grace) {
                layerTimeline.materializeLayers(at: time)
            }
            if let previousTarget, previousTarget.identity != target.identity {
                let cancellationSource = attemptLedger.latestSource(for: previousTarget.identity) ?? source
                cancellationEffects.append(
                    .cancel(effectRequest(for: previousTarget, source: cancellationSource))
                )
                retirePlanningDemand(for: previousTarget.identity)
                attemptLedger.cancelAttempt(identity: previousTarget.identity)
            }
            register(target: target, readiness: readiness, source: source, at: time)

            guard suspensionReasons.isEmpty || canNavigateManuallyWhilePaused else {
                pendingTarget = target
                return cancellationEffects + effectsForPendingTarget(target, source: source)
            }

            if !canHoldPresentation {
                if readiness == .ready {
                    return cancellationEffects + beginIncomingFromLoading(target: target, source: source, at: time)
                }
                // Nothing is on screen: drop never-shown layers of replaced targets and their pending wake-up.
                cancellationEffects +=
                    scheduledWakeUp.map { wakeUp in
                        [ScenePresentationEffect.cancelWakeUp(generation: wakeUp.generation)]
                    } ?? []
                scheduledWakeUp = nil
                suspendedWakeUp = nil
                layerTimeline.keepOnly(target.identity)
                transitionKind = nil
                underlyingPhase = .loading
                pendingTarget = target
                return cancellationEffects + effectsForPendingTarget(target, source: source)
            }

            if readiness == .ready {
                return cancellationEffects + beginTransition(to: target, source: source, at: time)
            }
            return cancellationEffects
                + beginLoadingTransition(
                    to: target,
                    source: source,
                    manualPendingRestore: manualPendingRestore,
                    at: time
                )
                + effectsForPendingTarget(target, source: source)
        }

        private mutating func cancelUnseenManualPendingPresentation(
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            guard hasUnseenManualPendingPresentation,
                let restore = manualPendingPresentationRestore,
                let cancelledTarget = pendingTarget
            else {
                return reject("cancel-unseen-manual-pending-invalid")
            }
            let cancelledSource = attemptLedger.latestSource(for: cancelledTarget.identity) ?? .manualPrevious
            attemptLedger.cancelAttempt(identity: cancelledTarget.identity)

            let wakeUp: ScenePresentationSuspendedWakeUp?
            switch restore.apply(to: &self, cancelling: cancelledTarget.identity, at: time) {
            case .liveHeldPhoto(let restoredWakeUp):
                return continueLiveHeldPhoto(
                    wakeUp: restoredWakeUp, cancelling: cancelledTarget, source: cancelledSource, at: time
                )
            case .frozenPresentation(let restoredWakeUp):
                wakeUp = restoredWakeUp
            }

            let resumesRestoredPresentation = suspensionReasons.isEmpty && !isCurrentSceneManualStatic
            let resumesRestoredManualFadeWhilePaused =
                isManualNavigationWhilePaused && suspensionReasons == [.userPaused] && !isCurrentSceneManualStatic
                && (underlyingPhase == .transition || underlyingPhase == .incomingFromLoading)
            if resumesRestoredPresentation {
                stableVisibleClock?.resume(at: time)
                layerTimeline.resumeMotion(
                    at: time,
                    isReduceMotionEnabled: isReduceMotionEnabled,
                    defersIncomingMotionUntilFade: underlyingPhase == .transition,
                    enablesMotion: false
                )
            }
            // A pause/background restore brings back the frozen fade, so cancelling an unseen pending target must not
            // rewrite the fade start; a manual short crossfade that was just triggered continues from the same sample.

            if resumesRestoredPresentation || resumesRestoredManualFadeWhilePaused {
                layerTimeline.resumeLayerFades(
                    at: time, shouldResumeMotion: resumesRestoredPresentation,
                    isReduceMotionEnabled: isReduceMotionEnabled)
            }

            var effects: [ScenePresentationEffect] = [
                .cancel(effectRequest(for: cancelledTarget, source: cancelledSource))
            ]
            if let restoredPendingTarget = pendingTarget,
                targetReadiness[restoredPendingTarget.identity] == .pending
            {
                effects += restartRestoredPendingTarget(
                    restoredPendingTarget,
                    at: time
                )
            }
            if let wakeUp {
                let deadline = time + wakeUp.remaining
                if wakeUp.purpose == .graceDeadline {
                    graceDeadline = deadline
                }
                if shouldFreezeNewLayersForCurrentSuspension {
                    suspendedWakeUp = ScenePresentationSuspendedWakeUp(
                        generation: wakeUp.generation,
                        purpose: wakeUp.purpose,
                        remaining: wakeUp.remaining
                    )
                } else {
                    effects += scheduleWakeUp(
                        generation: wakeUp.generation,
                        purpose: wakeUp.purpose,
                        deadline: deadline,
                        at: time
                    )
                }
            }
            return effects
        }

        /// The held photo kept its own clocks on screen, so only the withheld deadline and hidden targets come back.
        private mutating func continueLiveHeldPhoto(
            wakeUp: ScenePresentationSuspendedWakeUp?,
            cancelling cancelledTarget: ScenePresentationTarget,
            source cancelledSource: ScenePresentationRequestSource,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            var effects: [ScenePresentationEffect] = [
                .cancel(effectRequest(for: cancelledTarget, source: cancelledSource))
            ]
            if let restoredPendingTarget = pendingTarget,
                targetReadiness[restoredPendingTarget.identity] == .pending
            {
                installHiddenLayerIfNeeded(target: restoredPendingTarget, at: time)
                effects += restartRestoredPendingTarget(restoredPendingTarget, at: time)
            }
            if underlyingPhase == .transition, let pendingTarget {
                // The raised picture finishes its short fades, then the interrupted target settles as usual.
                let remaining = layerTimeline.remainingFadeDuration(at: time)
                effects += scheduleWakeUp(
                    generation: pendingTarget.identity.generation,
                    purpose: .transitionCompletion,
                    deadline: time + remaining,
                    at: time
                )
            } else if underlyingPhase == .stablePhoto, !isCurrentSceneManualStatic,
                let currentTarget,
                let stableVisibleClock
            {
                // The stable clock kept running with the photo, so the deadline it implies has not moved.
                let remaining = max(0, currentTarget.lifecycle.frozenInterval - stableVisibleClock.activeTime(at: time))
                effects += scheduleWakeUp(
                    generation: currentTarget.identity.generation,
                    purpose: .stableDeadline,
                    deadline: time + remaining,
                    at: time
                )
            } else if let wakeUp {
                let deadline = time + wakeUp.remaining
                if wakeUp.purpose == .graceDeadline {
                    graceDeadline = deadline
                }
                effects += scheduleWakeUp(
                    generation: wakeUp.generation,
                    purpose: wakeUp.purpose,
                    deadline: deadline,
                    at: time
                )
            }
            return effects
        }

        /// An automatic target cancelled by a manual pending target must re-enter the caller with a new attempt; the
        /// old task/barrier was already ended by the cancel.

        private mutating func restartRestoredPendingTarget(
            _ target: ScenePresentationTarget,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            let source = attemptLedger.latestSource(for: target.identity) ?? .automatic
            attemptLedger.beginPendingAttempt(identity: target.identity, source: source, at: time)
            return effectsForPendingTarget(target, source: source)
        }

        private mutating func beginManualNavigationWhilePaused() {
            // The old automatic deadline was frozen at pause; after a manual slide change, only Play may create a new
            // full deadline.
            scheduledWakeUp = nil
            suspendedWakeUp = nil
            isTransitionCompletionPending = false
            isManualNavigationWhilePaused = true
            isCurrentSceneManualStatic = false
        }

        private mutating func register(
            target: ScenePresentationTarget,
            readiness: ScenePresentationTargetReadiness,
            source: ScenePresentationRequestSource,
            at time: TimeInterval
        ) {
            pendingTarget = target
            installHiddenLayerIfNeeded(target: target, at: time)
            attemptLedger.registerAttempt(
                identity: target.identity,
                source: source,
                readiness: readiness,
                at: time
            )
        }

        private func effectRequest(
            for target: ScenePresentationTarget,
            source: ScenePresentationRequestSource
        ) -> ScenePresentationEffectRequest {
            ScenePresentationEffectRequest(identity: target.identity, source: source)
        }

        private func effectsForPendingTarget(
            _ target: ScenePresentationTarget,
            source: ScenePresentationRequestSource
        ) -> [ScenePresentationEffect] {
            let request = effectRequest(for: target, source: source)
            return [.restartPreparation(request), .download(request)]
        }

        private mutating func planningEffect(
            for target: ScenePresentationTarget,
            purpose: ScenePresentationPlanningPurpose
        ) -> ScenePresentationEffect {
            planningRequestSequence += 1
            let request = ScenePresentationPlanningRequest(
                tag: planningRequestSequence, target: effectRequest(for: target, source: .automatic), purpose: purpose)
            // The executor skips user-paused commands, so keep its previously executed demand applicable.
            if !suspensionReasons.contains(.userPaused) {
                outstandingPlanningRequest = request
            }
            return .plan(request)
        }

        private mutating func retirePlanningDemand(for identity: ScenePresentationIdentity) {
            if outstandingPlanningRequest?.target.identity == identity {
                outstandingPlanningRequest = nil
            }
        }

        // Autoplay reached its deadline without a prepared scene and only a finished plan can move it on.
        var isWaitingForAutomaticPlan: Bool {
            suspensionReasons.isEmpty && outstandingPlanningRequest.map(isPlanningRequestApplicable) == true
        }

        private func isPlanningRequestApplicable(_ request: ScenePresentationPlanningRequest) -> Bool {
            guard outstandingPlanningRequest == request, !suspensionReasons.contains(.userPaused),
                currentTarget?.identity == request.target.identity || pendingTarget?.identity == request.target.identity
            else { return false }
            // Preserve admission when a manual target fails while the original demand's photo is still current.
            return underlyingPhase == .stablePhoto
                || pendingTarget.map { targetReadiness[$0.identity] == .failed } == true
        }

        private mutating func beginTransition(
            to target: ScenePresentationTarget,
            source: ScenePresentationRequestSource,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            manualPendingPresentationRestore = nil
            let pacing =
                source.isManual
                ? ScenePresentationPacingPolicy.manualReady
                : ScenePresentationPacingPolicy.automatic
            layerTimeline.convertVisibleLayersToOutgoing(pacing: pacing, at: time)
            pendingTarget = target
            attemptLedger.setReadiness(.ready, for: target.identity)
            currentTarget = target
            promoteHiddenLayer(
                target: target,
                fadeStartTime: time + pacing.incomingDelay,
                fadeDuration: pacing.incomingFadeDuration,
                at: time
            )
            underlyingPhase = .transition
            transitionKind = .readyPhoto
            stableVisibleClock = nil
            graceDeadline = nil
            return scheduleWakeUp(
                generation: target.identity.generation,
                purpose: .transitionCompletion,
                deadline: time + pacing.completionDuration,
                at: time
            )
        }

        private mutating func beginLoadingTransition(
            to target: ScenePresentationTarget,
            source: ScenePresentationRequestSource,
            manualPendingRestore: ManualPendingPresentationRestore? = nil,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            if source.isManual {
                return holdPresentationForManualTarget(target, manualPendingRestore: manualPendingRestore, at: time)
            }
            layerTimeline.convertVisibleLayersToOutgoing(pacing: ScenePresentationPacingPolicy.automatic, at: time)
            installHiddenLayerIfNeeded(target: target, at: time)
            pendingTarget = target
            currentTarget = target
            underlyingPhase = .transition
            transitionKind = .loading
            stableVisibleClock = nil
            graceDeadline = nil
            return scheduleWakeUp(
                generation: target.identity.generation,
                purpose: .transitionCompletion,
                deadline: time + SceneLifecycleContract.transitionDuration,
                at: time
            )
        }

        /// Keeps what the user was looking at on screen while the manual target decodes behind it, so there is no loading gap.
        private mutating func holdPresentationForManualTarget(
            _ target: ScenePresentationTarget,
            manualPendingRestore: ManualPendingPresentationRestore?,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            if let manualPendingRestore {
                manualPendingPresentationRestore = manualPendingRestore
            }
            let cancellationEffects =
                scheduledWakeUp.map { wakeUp in
                    [ScenePresentationEffect.cancelWakeUp(generation: wakeUp.generation)]
                } ?? []
            scheduledWakeUp = nil
            suspendedWakeUp = nil
            if let manualPendingRestore,
                let raised = manualPendingRestore.raisedForHold(
                    history: history,
                    latestSource: { attemptLedger.latestSource(for: $0) },
                    shouldResumeMotion: suspensionReasons.isEmpty,
                    at: time
                )
            {
                // A frame caught mid-transition may be dim: bring a photo the user has seen back up instead.
                layerTimeline = raised.timeline
                manualPendingPresentationRestore = raised.restore
                stableVisibleClock = nil
            } else {
                // A settled or already raised photo keeps its own clocks; never-shown layers of replaced targets leave.
                layerTimeline.discardHiddenLayers(except: target.identity, at: time)
            }
            installHiddenLayerIfNeeded(target: target, at: time)
            pendingTarget = target
            currentTarget = manualPendingPresentationRestore?.currentTarget ?? currentTarget
            underlyingPhase = .grace
            transitionKind = nil
            graceDeadline = nil
            return cancellationEffects
        }

        private mutating func beginIncomingFromLoading(
            target: ScenePresentationTarget,
            source: ScenePresentationRequestSource,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            manualPendingPresentationRestore = nil
            let pacing =
                source.isManual
                ? ScenePresentationPacingPolicy.manualReady
                : ScenePresentationPacingPolicy.automaticIncoming
            layerTimeline.materializeLayers(at: time)
            currentTarget = target
            pendingTarget = target
            attemptLedger.setReadiness(.ready, for: target.identity)
            promoteHiddenLayer(
                target: target,
                fadeStartTime: time + pacing.incomingDelay,
                fadeDuration: pacing.incomingFadeDuration,
                at: time
            )
            underlyingPhase = .incomingFromLoading
            transitionKind = .readyPhoto
            stableVisibleClock = nil
            graceDeadline = nil
            return scheduleWakeUp(
                generation: target.identity.generation,
                purpose: .transitionCompletion,
                deadline: time + pacing.completionDuration,
                at: time
            )
        }

        private mutating func completeTransition(at time: TimeInterval) -> [ScenePresentationEffect] {
            layerTimeline.materializeLayers(at: time)
            switch underlyingPhase {
            case .transition:
                guard let pendingTarget else {
                    diagnostics.append("transition-without-target")
                    return []
                }
                switch transitionKind {
                case .readyPhoto:
                    return settleIncoming(target: pendingTarget, at: time)
                case .loading:
                    layerTimeline.removeOutgoingLayers()
                    if targetReadiness[pendingTarget.identity] == .ready {
                        return beginIncomingFromLoading(
                            target: pendingTarget,
                            source: attemptLedger.latestSource(for: pendingTarget.identity) ?? .automatic,
                            at: time
                        )
                    }
                    underlyingPhase = .loading
                    transitionKind = nil
                    return []
                case .none:
                    diagnostics.append("transition-without-kind")
                    return []
                }
            case .incomingFromLoading:
                guard let currentTarget else {
                    diagnostics.append("incoming-without-target")
                    return []
                }
                return settleIncoming(target: currentTarget, at: time)
            default:
                diagnostics.append("transition-complete-invalid-phase")
                return []
            }
        }

        private mutating func settleIncoming(
            target: ScenePresentationTarget,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            layerTimeline.settleIncoming(target.identity, at: time)
            let settlesAsManualStaticScene = isManualNavigationWhilePaused
            let startsStableClockFrozen = settlesAsManualStaticScene || shouldFreezeNewLayersForCurrentSuspension
            let settledTarget =
                startsStableClockFrozen
                ? target.replacingVisibleIncomingFadeDuration(0)
                : target
            currentTarget = settledTarget
            pendingTarget = nil
            underlyingPhase = .stablePhoto
            stableVisibleClock =
                startsStableClockFrozen
                ? SceneActiveTimeClock(accumulatedActiveTime: 0, activeAnchorTime: nil)
                : SceneActiveTimeClock(startedAt: time)
            transitionKind = nil
            isCurrentSceneManualStatic = settlesAsManualStaticScene
            isManualNavigationWhilePaused = false
            guard !settlesAsManualStaticScene else { return [] }
            return scheduleWakeUp(
                generation: settledTarget.identity.generation,
                purpose: .stableDeadline,
                deadline: time + settledTarget.lifecycle.frozenInterval,
                at: time
            )
        }

        private mutating func receiveReady(
            identity: ScenePresentationIdentity,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            guard pendingTarget?.identity == identity,
                targetReadiness[identity] != nil
            else {
                return reject("stale-ready")
            }
            attemptLedger.recordReady(identity: identity)
            // With autoplay off at startup, the first scene must still become visible after Ready; only settle the
            // presentation, without resuming motion or the automatic deadline.

            if suspensionReasons == [.userPaused],
                !isManualNavigationWhilePaused,
                underlyingPhase == .loading,
                let pendingTarget
            {
                _ = beginIncomingFromLoading(target: pendingTarget, source: .automatic, at: time)
                return settleIncoming(target: pendingTarget, at: time)
            }
            if suspensionReasons == [.userPaused], !isManualNavigationWhilePaused, let pendingTarget,
                let effects = beginPausedManualCrossfadeIfHeld(to: pendingTarget, at: time)
            {
                return effects
            }
            // After a pause, manual next/back plays a short ~0.3 s crossfade and then stays still; other pause reasons
            // still must not advance Ready.

            guard suspensionReasons.isEmpty || (isManualNavigationWhilePaused && suspensionReasons == [.userPaused])
            else { return [] }
            let source = attemptLedger.latestSource(for: identity) ?? .automatic
            switch underlyingPhase {
            case .grace:
                // When the target becomes Ready during grace, start the photo transition at once instead of waiting out
                // the old scene's remaining grace.

                if let pendingTarget {
                    if suspensionReasons.isEmpty, let raiseEnd = layerTimeline.raisedHeldPhotoEnd(at: time) {
                        // A crossfade from a photo still coming back up would start dim; it starts once it is up.
                        return scheduleWakeUp(
                            generation: pendingTarget.identity.generation,
                            purpose: .graceDeadline,
                            deadline: raiseEnd,
                            at: time
                        )
                    }
                    return beginTransition(to: pendingTarget, source: source, at: time)
                }
            case .loading:
                if let pendingTarget {
                    return beginIncomingFromLoading(target: pendingTarget, source: source, at: time)
                }
            case .transition:
                break
            default:
                break
            }
            return []
        }

        /// A pause that arrives while a manual target is held still lets that target cross fade in, then hold still.
        private mutating func beginPausedManualCrossfadeIfHeld(
            to pendingTarget: ScenePresentationTarget,
            at time: TimeInterval
        ) -> [ScenePresentationEffect]? {
            guard underlyingPhase == .grace,
                hasUnseenManualPendingPresentation,
                targetReadiness[pendingTarget.identity] == .ready
            else {
                return nil
            }
            #if DEBUG
            if suspensionReasons == [.userPaused] {
                let scene = PlaybackLifecycleTimeline.sceneKey(pendingTarget.identity)
                PlaybackLifecycleTimeline.shared.record(
                    "pauseHeldCrossfadeException", scene: scene, exceptionBasis: "heldManualTargetReady",
                    transitionScene: scene,
                    transitionSource: attemptLedger.latestSource(for: pendingTarget.identity)?.rawValue ?? "manualNext")
            }
            #endif
            isManualNavigationWhilePaused = true
            suspendedWakeUp = nil
            return beginTransition(
                to: pendingTarget,
                source: attemptLedger.latestSource(for: pendingTarget.identity) ?? .manualNext,
                at: time
            )
        }

        private mutating func receiveFailure(
            identity: ScenePresentationIdentity,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            guard pendingTarget?.identity == identity,
                targetReadiness[identity] != nil
            else {
                return reject("stale-failure")
            }
            attemptLedger.recordFailure(identity: identity)
            guard let pendingTarget else { return [] }

            let failedOutcomeCount = attemptLedger.failedOutcomeCount(for: identity)
            let source = attemptLedger.latestSource(for: identity) ?? .automatic
            let request = effectRequest(for: pendingTarget, source: source)
            if failedOutcomeCount <= SceneLifecycleContract.retryLimit {
                let nextAttempt = attemptLedger.beginPendingAttempt(identity: identity, source: source, at: time)
                return [.retry(request, attemptNumber: nextAttempt)]
            }

            attemptLedger.recordExhaustion(identity: identity)
            if source == .automatic {
                return [planningEffect(for: pendingTarget, purpose: .replaceExhaustedTarget)]
            }
            return [.requestManualDirection(source)]
        }

        private mutating func suspend(
            reason: ScenePresentationSuspensionReason,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            let shouldFreeze =
                !suspensionReasons.contains(reason) && (suspensionReasons.isEmpty || reason == .background)
            suspensionReasons.insert(reason)
            guard shouldFreeze else { return [] }
            if let effects = fadeInNextPhotoIfPausedInFadeGap(at: time) {
                return effects
            }
            stableVisibleClock?.suspend(at: time)
            layerTimeline.suspendMotion(at: time)
            if layerTimeline.raisedHeldPhotoEnd(at: time) != nil {
                #if DEBUG
                if reason == .userPaused, let heldIdentity = layerTimeline.lifecycleTimelineRaisedIdentityForTesting {
                    PlaybackLifecycleTimeline.shared.record(
                        "pauseManualHoldException", scene: PlaybackLifecycleTimeline.sceneKey(heldIdentity),
                        exceptionBasis: "manualHoldRaise")
                }
                #endif
                // A photo being raised for a manual hold, or kept up after Previous cancelled that hold, finishes its
                // short fade during a user pause, like manual navigation. Nobody sees the background, so there it ends
                // at once rather than coming back dim.
                if reason == .background {
                    layerTimeline.finishRaisingHeldPhoto()
                }
            } else {
                layerTimeline.freezeLayerFadeSamples(at: time)
            }
            var effects: [ScenePresentationEffect] = []
            if let wakeUp = scheduledWakeUp {
                scheduledWakeUp = nil
                suspendedWakeUp = ScenePresentationSuspendedWakeUp(
                    generation: wakeUp.generation,
                    purpose: wakeUp.purpose,
                    remaining: max(0, wakeUp.deadline - time)
                )
                effects.append(.cancelWakeUp(generation: wakeUp.generation))
            }
            // A ready manual target waiting for its raised photo to come fully up would wait for a wake-up that does not
            // run while paused; like any held target that is ready during a pause, it cross fades in now.
            if reason == .userPaused, suspensionReasons == [.userPaused], let pendingTarget,
                let crossfade = beginPausedManualCrossfadeIfHeld(to: pendingTarget, at: time)
            {
                return effects + crossfade
            }
            return effects
        }

        /// The automatic fade-out ends before the delayed fade-in starts, so a user pause in that gap would freeze an
        /// empty frame. The next photo fades in with the short manual pacing instead and then holds still, as it does
        /// for manual navigation while paused.
        private mutating func fadeInNextPhotoIfPausedInFadeGap(at time: TimeInterval) -> [ScenePresentationEffect]? {
            let pacing = ScenePresentationPacingPolicy.manualReady
            guard suspensionReasons == [.userPaused],
                underlyingPhase == .transition,
                transitionKind == .readyPhoto,
                !layerTimeline.hasVisibleLayers(at: time),
                let pendingTarget,
                layerTimeline.startPausedIncoming(pendingTarget.identity, pacing: pacing, at: time)
            else {
                return nil
            }
            beginManualNavigationWhilePaused()
            #if DEBUG
            PlaybackLifecycleTimeline.shared.record(
                "pauseFadeGapException", scene: PlaybackLifecycleTimeline.sceneKey(pendingTarget.identity),
                exceptionBasis: "automaticInvisibleGap")
            #endif
            return scheduleWakeUp(
                generation: pendingTarget.identity.generation,
                purpose: .transitionCompletion,
                deadline: time + pacing.completionDuration,
                at: time
            )
        }

        private mutating func resume(
            reason: ScenePresentationSuspensionReason,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            guard suspensionReasons.remove(reason) != nil else {
                diagnostics.append("resume-missing-reason")
                return []
            }
            let shouldResumeAutomaticPlayback = suspensionReasons.isEmpty
            let shouldResumeManualTransitionWhilePaused =
                isManualNavigationWhilePaused && suspensionReasons == [.userPaused]
            let shouldReconcilePausedReadyLoadingTarget: Bool
            if let pendingTarget {
                shouldReconcilePausedReadyLoadingTarget =
                    suspensionReasons == [.userPaused] && targetReadiness[pendingTarget.identity] == .ready
                    && (underlyingPhase == .loading
                        || (underlyingPhase == .grace && hasUnseenManualPendingPresentation))
            } else {
                shouldReconcilePausedReadyLoadingTarget = false
            }
            guard
                shouldResumeAutomaticPlayback || shouldResumeManualTransitionWhilePaused
                    || shouldReconcilePausedReadyLoadingTarget
            else {
                return []
            }
            if isCurrentSceneManualStatic,
                let currentTarget
            {
                guard shouldResumeAutomaticPlayback else { return [] }
                resumeManualStaticMotion(currentTarget: currentTarget, time: time)
                suspendedWakeUp = nil
                return scheduleWakeUp(
                    generation: currentTarget.identity.generation,
                    purpose: .stableDeadline,
                    deadline: time + currentTarget.lifecycle.frozenInterval,
                    at: time
                )
            }
            if shouldResumeAutomaticPlayback {
                resumeAutomaticLayerMotion(time: time)
            }
            if shouldResumeAutomaticPlayback, isManualNavigationWhilePaused {
                // After Play is pressed during a pending target or short crossfade, later Ready/completion must follow
                // autoplay semantics again.

                updateCurrentTargetForResumedManualIncoming(at: time)
                isManualNavigationWhilePaused = false
            }
            layerTimeline.resumeLayerFades(
                at: time, shouldResumeMotion: shouldResumeAutomaticPlayback,
                isReduceMotionEnabled: isReduceMotionEnabled)
            if isTransitionCompletionPending {
                isTransitionCompletionPending = false
                suspendedWakeUp = nil
                return completeTransition(at: time)
            }
            if let pendingTarget,
                targetReadiness[pendingTarget.identity] == .ready
            {
                if suspensionReasons == [.userPaused],
                    !isManualNavigationWhilePaused,
                    underlyingPhase == .loading
                {
                    _ = beginIncomingFromLoading(target: pendingTarget, source: .automatic, at: time)
                    return settleIncoming(target: pendingTarget, at: time)
                }
                if suspensionReasons == [.userPaused], !isManualNavigationWhilePaused,
                    let effects = beginPausedManualCrossfadeIfHeld(to: pendingTarget, at: time)
                {
                    return effects
                }
                switch underlyingPhase {
                case .grace:
                    // No progress in the background; on returning to the foreground, a grace target that is already
                    // Ready starts its photo transition at once.

                    suspendedWakeUp = nil
                    if suspensionReasons.isEmpty, let raiseEnd = layerTimeline.raisedHeldPhotoEnd(at: time) {
                        // Play during a raise waits for the raised photo, as a target that is ready while playing does.
                        return scheduleWakeUp(
                            generation: pendingTarget.identity.generation,
                            purpose: .graceDeadline,
                            deadline: raiseEnd,
                            at: time
                        )
                    }
                    return beginTransition(
                        to: pendingTarget,
                        source: attemptLedger.latestSource(for: pendingTarget.identity) ?? .automatic,
                        at: time
                    )
                case .loading:
                    suspendedWakeUp = nil
                    return beginIncomingFromLoading(
                        target: pendingTarget,
                        source: attemptLedger.latestSource(for: pendingTarget.identity) ?? .automatic,
                        at: time
                    )
                default:
                    break
                }
            }
            // Pause may drop a prepared completion after the stable wake has already been consumed.
            var planningEffects: [ScenePresentationEffect] = []
            if reason == .userPaused, let request = outstandingPlanningRequest, isPlanningRequestApplicable(request) {
                planningEffects.append(.plan(request))
            }
            guard let suspendedWakeUp else { return planningEffects }
            self.suspendedWakeUp = nil
            return scheduleWakeUp(
                generation: suspendedWakeUp.generation,
                purpose: suspendedWakeUp.purpose,
                deadline: time + suspendedWakeUp.remaining,
                at: time
            ) + planningEffects
        }

        /// On Play, a visible manual short crossfade continues from the current sample; a hidden layer that is not
        /// Ready keeps its original window.

        private mutating func updateCurrentTargetForResumedManualIncoming(at time: TimeInterval) {
            guard let currentTarget,
                underlyingPhase == .transition || underlyingPhase == .incomingFromLoading,
                let remainingFade = layerTimeline.remainingIncomingFadeDuration(for: currentTarget.identity, at: time)
            else {
                return
            }

            let adjustedTarget = currentTarget.replacingVisibleIncomingFadeDuration(remainingFade)
            self.currentTarget = adjustedTarget
            if pendingTarget?.identity == adjustedTarget.identity {
                pendingTarget = adjustedTarget
            }
        }

        private mutating func updateReduceMotion(_ isEnabled: Bool, at time: TimeInterval) {
            guard isEnabled != isReduceMotionEnabled else { return }
            isReduceMotionEnabled = isEnabled
            if isEnabled || !isManualNavigationWhilePaused {
                layerTimeline.reconcileReduceMotion(
                    isEnabled,
                    at: time,
                    canResumeUnseenMotion: !isEnabled && suspensionReasons.isEmpty
                )
            }

            // The capture behind a held manual target must follow the toggle too, or cancelling restores a stale freeze.

            if var restore = manualPendingPresentationRestore {
                restore.reconcileReduceMotion(isEnabled, at: time)
                manualPendingPresentationRestore = restore
            }
        }

        private mutating func reject(_ diagnostic: String) -> [ScenePresentationEffect] {
            diagnostics.append(diagnostic)
            return []
        }

        private mutating func scheduleWakeUp(
            generation: UUID,
            purpose: ScenePresentationWakeUpPurpose,
            deadline: TimeInterval,
            at time: TimeInterval
        ) -> [ScenePresentationEffect] {
            if shouldFreezeNewLayersForCurrentSuspension {
                scheduledWakeUp = nil
                suspendedWakeUp = ScenePresentationSuspendedWakeUp(
                    generation: generation,
                    purpose: purpose,
                    remaining: max(0, deadline - time)
                )
                return []
            }
            scheduledWakeUp = ScenePresentationScheduledWakeUp(
                generation: generation,
                purpose: purpose,
                deadline: deadline
            )
            suspendedWakeUp = nil
            return [.scheduleWakeUp(generation: generation, deadline: deadline)]
        }
        private mutating func resumeManualStaticMotion(
            currentTarget: ScenePresentationTarget,
            time: TimeInterval
        ) {
            isCurrentSceneManualStatic = false
            stableVisibleClock?.resume(at: time)
            layerTimeline.resumeManualStaticMotion(
                currentTarget.identity, at: time, isReduceMotionEnabled: isReduceMotionEnabled
            )
        }

        private mutating func resumeAutomaticLayerMotion(
            time: TimeInterval
        ) {
            stableVisibleClock?.resume(at: time)
            layerTimeline.resumeMotion(
                at: time,
                isReduceMotionEnabled: isReduceMotionEnabled,
                defersIncomingMotionUntilFade: underlyingPhase == .transition,
                enablesMotion: true
            )
        }

        private mutating func installHiddenLayerIfNeeded(target: ScenePresentationTarget, at time: TimeInterval) {
            layerTimeline.installHiddenLayerIfNeeded(
                target: target, at: time,
                shouldFreezeNewLayersForCurrentSuspension: shouldFreezeNewLayersForCurrentSuspension,
                isReduceMotionEnabled: isReduceMotionEnabled,
                isManualNavigationWhilePaused: isManualNavigationWhilePaused
            )
        }

        private mutating func promoteHiddenLayer(
            target: ScenePresentationTarget, fadeStartTime: TimeInterval, fadeDuration: TimeInterval,
            at time: TimeInterval
        ) {
            layerTimeline.promoteHiddenLayer(
                target: target, fadeStartTime: fadeStartTime, fadeDuration: fadeDuration, at: time,
                shouldFreezeNewLayersForCurrentSuspension: shouldFreezeNewLayersForCurrentSuspension,
                isReduceMotionEnabled: isReduceMotionEnabled,
                isManualNavigationWhilePaused: isManualNavigationWhilePaused
            )
        }

    }

    /// Attempt facts only; retry admission, replacement and planning demand remain reducer decisions.
    private struct ScenePresentationAttemptLedger: Equatable, Sendable {
        private(set) var readiness: [ScenePresentationIdentity: ScenePresentationTargetReadiness] = [:]
        private(set) var records: [TargetAttemptRecord] = []

        var summary: TargetAttemptSummary { TargetAttemptSummary(records: records) }

        mutating func setReadiness(
            _ readiness: ScenePresentationTargetReadiness, for identity: ScenePresentationIdentity
        ) {
            self.readiness[identity] = readiness
        }

        /// Manual restoration rolls readiness back while retaining every accumulated attempt.
        mutating func restoreReadiness(_ readiness: [ScenePresentationIdentity: ScenePresentationTargetReadiness]) {
            self.readiness = readiness
        }

        @discardableResult
        mutating func registerAttempt(
            identity: ScenePresentationIdentity,
            source: ScenePresentationRequestSource,
            readiness: ScenePresentationTargetReadiness,
            at time: TimeInterval
        ) -> Int {
            let attemptNumber = appendAttempt(identity: identity, source: source, readiness: readiness, at: time)
            self.readiness[identity] = readiness
            return attemptNumber
        }

        private mutating func appendAttempt(
            identity: ScenePresentationIdentity,
            source: ScenePresentationRequestSource,
            readiness: ScenePresentationTargetReadiness,
            at time: TimeInterval
        ) -> Int {
            let attemptNumber = recordsForTarget(identity).count + 1
            records.append(
                TargetAttemptRecord(
                    identity: identity,
                    source: source,
                    attemptNumber: attemptNumber,
                    startedAt: time,
                    outcome: readiness == .ready ? .ready : readiness == .failed ? .failed : .pending
                )
            )
            return attemptNumber
        }

        @discardableResult
        mutating func beginPendingAttempt(
            identity: ScenePresentationIdentity,
            source: ScenePresentationRequestSource,
            at time: TimeInterval
        ) -> Int {
            registerAttempt(identity: identity, source: source, readiness: .pending, at: time)
        }

        mutating func recordReady(identity: ScenePresentationIdentity) {
            readiness[identity] = .ready
            updateLatestAttempt(identity: identity, outcome: .ready)
        }

        mutating func recordFailure(identity: ScenePresentationIdentity) {
            readiness[identity] = .failed
            updateLatestAttempt(identity: identity, outcome: .failed)
        }

        mutating func recordExhaustion(identity: ScenePresentationIdentity) {
            updateLatestAttempt(identity: identity, outcome: .exhausted)
        }

        mutating func cancelAttempt(identity: ScenePresentationIdentity) {
            guard
                let index = records.lastIndex(where: {
                    $0.matches(identity) && $0.outcome == .pending
                })
            else {
                return
            }
            records[index].outcome = .cancelled
        }

        func failedOutcomeCount(for identity: ScenePresentationIdentity) -> Int {
            recordsForTarget(identity).filter { $0.outcome == .failed }.count
        }

        func latestSource(for identity: ScenePresentationIdentity) -> ScenePresentationRequestSource? {
            records.last(where: { $0.matches(identity) })?.source
        }

        private func recordsForTarget(_ identity: ScenePresentationIdentity) -> [TargetAttemptRecord] {
            records.filter { $0.matches(identity) }
        }

        private mutating func updateLatestAttempt(identity: ScenePresentationIdentity, outcome: TargetAttemptOutcome) {
            guard
                let index = records.lastIndex(where: { $0.matches(identity) })
            else {
                return
            }
            records[index].outcome = outcome
        }
    }

    /// Value-only layer storage and sampling; the reducer supplies every lifecycle decision.
    private struct ScenePresentationLayerTimeline: Equatable, Sendable {
        /// Opacity at or below which a fading-out layer counts as gone; far below anything a display can show.
        private static let fadedOutOpacity = 0.000_001
        private var layers: [ScenePresentationLayerState] = []

        private struct ScenePresentationLayerState: Equatable, Sendable {
            let identity: ScenePresentationIdentity
            var role: ScenePresentationLayerRole
            var opacityAtFadeStart: Double
            var fadeStartTime: TimeInterval?
            var fadeDuration: TimeInterval
            var suspendedFadeDelay: TimeInterval?
            var motionClock: SceneActiveTimeClock
            var isMotionEnabled: Bool
            /// A seen photo keeps its current sample when Reduce Motion is on; turning the setting off later must not
            /// restart it on a background/foreground return.

            var isMotionFrozenByReduceMotion: Bool
            var isPresentationReady: Bool
            /// Raised back to full opacity out of a transition that a manual press interrupted.
            var isRaisedForHold = false

            func opacity(at time: TimeInterval) -> Double {
                guard let fadeStartTime, fadeDuration > 0 else {
                    return min(1, max(0, opacityAtFadeStart))
                }

                let elapsed = max(0, time - fadeStartTime)
                switch role {
                case .outgoing:
                    return min(1, max(0, opacityAtFadeStart * (1 - elapsed / fadeDuration)))
                case .incoming:
                    return min(1, max(0, opacityAtFadeStart + (1 - opacityAtFadeStart) * elapsed / fadeDuration))
                case .stable:
                    return min(1, max(0, opacityAtFadeStart))
                }
            }

            func renderLayer(at time: TimeInterval) -> SceneRenderLayer {
                SceneRenderLayer(
                    identity: identity,
                    role: role,
                    opacity: opacity(at: time),
                    motionActiveTime: motionClock.activeTime(at: time),
                    isMotionEnabled: isMotionEnabled,
                    fadeStartTime: fadeStartTime,
                    fadeDuration: fadeDuration,
                    isPresentationReady: isPresentationReady
                )
            }
        }

        func renderLayers(at time: TimeInterval) -> [SceneRenderLayer] {
            layers.map { $0.renderLayer(at: time) }
        }

        func hasVisibleLayers(at time: TimeInterval) -> Bool {
            layers.contains { $0.opacity(at: time) > 0 }
        }

        var hasOutgoingLayers: Bool { layers.contains { $0.role == .outgoing } }

        func hasOnlyStableVisibleLayers(at time: TimeInterval) -> Bool {
            let visible = layers.filter { $0.opacity(at: time) > 0 }
            return !visible.isEmpty && visible.allSatisfy { $0.role == .stable }
        }

        func canBecomeVisible(_ identity: ScenePresentationIdentity, at time: TimeInterval) -> Bool {
            layers.contains {
                $0.identity == identity && ($0.role == .incoming || $0.role == .stable)
                    && $0.isPresentationReady && $0.opacity(at: time) > 0
            }
        }

        func frozen(at time: TimeInterval) -> Self {
            var copy = self
            copy.freezeLayerFadeSamples(at: time)
            copy.suspendMotion(at: time)
            return copy
        }

        mutating func suspendMotion(at time: TimeInterval) {
            for index in layers.indices { layers[index].motionClock.suspend(at: time) }
        }

        mutating func keepOnly(_ identity: ScenePresentationIdentity) {
            layers.removeAll { $0.identity != identity }
        }

        mutating func removeOutgoingLayers() { layers.removeAll { $0.role == .outgoing } }

        mutating func discardHiddenLayers(except identity: ScenePresentationIdentity, at time: TimeInterval) {
            layers.removeAll { $0.identity != identity && $0.opacity(at: time) <= 0 }
        }

        mutating func continueHeldLayers(
            from captured: Self, cancelling cancelledIdentity: ScenePresentationIdentity,
            restarting restartingIdentity: ScenePresentationIdentity?, at time: TimeInterval
        ) {
            layers.removeAll { $0.identity == cancelledIdentity }
            if let restartingIdentity {
                // A restarted target decodes again behind the held photo, from a fresh hidden layer.
                layers.removeAll { $0.identity == restartingIdentity && $0.role == .outgoing }
            }
            let liveIdentities = Set(layers.map(\.identity))
            layers += captured.layers.filter { $0.opacity(at: time) <= 0 && !liveIdentities.contains($0.identity) }
        }

        func remainingFadeDuration(at time: TimeInterval) -> TimeInterval {
            layers.compactMap { layer in
                layer.fadeStartTime.map { max(0, $0 + layer.fadeDuration - time) }
            }.max() ?? 0
        }

        func raisedForHold(
            identity heldIdentity: ScenePresentationIdentity, pacing: ScenePresentationPacingPolicy,
            shouldResumeMotion: Bool, at time: TimeInterval
        ) -> Self {
            var raisedLayers: [ScenePresentationLayerState] = []
            for var layer in layers {
                let opacity = layer.opacity(at: time)
                let isHeld = layer.identity == heldIdentity
                guard isHeld || opacity > 0 else { continue }
                // Outgoing layers sit below incoming ones, so the held photo is drawn on top of what fades out.
                layer.role = isHeld ? .incoming : .outgoing
                layer.isRaisedForHold = isHeld
                layer.opacityAtFadeStart = opacity
                layer.fadeStartTime = time
                layer.fadeDuration =
                    isHeld ? pacing.incomingFadeDuration * (1 - opacity) : pacing.outgoingFadeDuration * opacity
                layer.suspendedFadeDelay = nil
                layer.isPresentationReady = isHeld || layer.isPresentationReady
                // The capture suspended every clock; only a photo that was actually moving picks its motion up again.
                if shouldResumeMotion, layer.isMotionEnabled, !layer.isMotionFrozenByReduceMotion {
                    layer.motionClock.resume(at: time)
                }
                raisedLayers.append(layer)
            }

            var raised = Self()
            raised.layers = raisedLayers
            return raised
        }

        mutating func settleIncoming(_ identity: ScenePresentationIdentity, at time: TimeInterval) {
            layers = layers.map { layer in
                guard layer.identity == identity else { return layer }
                var settled = layer
                settled.role = .stable
                settled.opacityAtFadeStart = 1
                settled.fadeStartTime = nil
                settled.fadeDuration = 0
                return settled
            }
            // Fades that end together can leave rounding residue (about 1e-16) on a photo that has faded out.
            layers.removeAll { $0.role == .outgoing && $0.opacity(at: time) <= Self.fadedOutOpacity }
        }

        mutating func startPausedIncoming(
            _ identity: ScenePresentationIdentity, pacing: ScenePresentationPacingPolicy, at time: TimeInterval
        ) -> Bool {
            guard
                let index = layers.firstIndex(where: {
                    $0.identity == identity && $0.role == .incoming && $0.isPresentationReady
                })
            else { return false }
            // The faded-out photo stays as an invisible outgoing layer, so EXIF keeps it until the next photo shows.
            layers[index].opacityAtFadeStart = 0
            layers[index].fadeStartTime = time + pacing.incomingDelay
            layers[index].fadeDuration = pacing.incomingFadeDuration
            layers[index].suspendedFadeDelay = nil
            layers[index].motionClock = SceneActiveTimeClock(accumulatedActiveTime: 0, activeAnchorTime: nil)
            layers[index].isMotionEnabled = false
            return true
        }

        func remainingIncomingFadeDuration(for identity: ScenePresentationIdentity, at time: TimeInterval)
            -> TimeInterval?
        {
            guard
                let index = layers.firstIndex(where: {
                    $0.identity == identity && $0.role == .incoming && $0.isPresentationReady
                })
            else { return nil }
            let layer = layers[index]
            let remainingFade: TimeInterval
            if let delay = layer.suspendedFadeDelay {
                remainingFade = max(0, delay) + max(0, layer.fadeDuration)
            } else if let fadeStartTime = layer.fadeStartTime {
                let remainingDelay = max(0, fadeStartTime - time)
                let elapsed = max(0, time - fadeStartTime)
                remainingFade = remainingDelay + max(0, layer.fadeDuration - elapsed)
            } else if layer.opacityAtFadeStart < 1 {
                remainingFade = max(0, layer.fadeDuration)
            } else {
                remainingFade = 0
            }

            return remainingFade
        }

        mutating func resumeManualStaticMotion(
            _ identity: ScenePresentationIdentity, at time: TimeInterval, isReduceMotionEnabled: Bool
        ) {
            for index in layers.indices where layers[index].identity == identity {
                if !isReduceMotionEnabled, !layers[index].isMotionFrozenByReduceMotion {
                    layers[index].isMotionEnabled = true
                    layers[index].motionClock.resume(at: time)
                }
            }
        }

        mutating func resumeMotion(
            at time: TimeInterval, isReduceMotionEnabled: Bool,
            defersIncomingMotionUntilFade: Bool, enablesMotion: Bool
        ) {
            for index in layers.indices where !layers[index].isMotionFrozenByReduceMotion {
                guard enablesMotion || layers[index].isMotionEnabled else { continue }
                // An incoming in a transition waits for its fade; the first scene may move immediately.
                let defersMotion =
                    defersIncomingMotionUntilFade && layers[index].role == .incoming
                    && layers[index].suspendedFadeDelay != nil
                guard !defersMotion, !isReduceMotionEnabled else { continue }
                if enablesMotion { layers[index].isMotionEnabled = true }
                layers[index].motionClock.resume(at: time)
            }
        }

        mutating func installHiddenLayerIfNeeded(
            target: ScenePresentationTarget,
            at time: TimeInterval,
            shouldFreezeNewLayersForCurrentSuspension: Bool,
            isReduceMotionEnabled: Bool,
            isManualNavigationWhilePaused: Bool
        ) {
            guard !layers.contains(where: { $0.identity == target.identity }) else { return }
            layers.append(
                ScenePresentationLayerState(
                    identity: target.identity,
                    role: .incoming,
                    opacityAtFadeStart: 0,
                    fadeStartTime: nil,
                    fadeDuration: SceneLifecycleContract.incomingFadeDuration,
                    suspendedFadeDelay: nil,
                    motionClock: shouldFreezeNewLayersForCurrentSuspension
                        ? SceneActiveTimeClock(accumulatedActiveTime: 0, activeAnchorTime: nil)
                        : SceneActiveTimeClock(startedAt: time),
                    isMotionEnabled: !isReduceMotionEnabled && !isManualNavigationWhilePaused
                        && !shouldFreezeNewLayersForCurrentSuspension,
                    isMotionFrozenByReduceMotion: false,
                    isPresentationReady: false
                ))
        }

        mutating func promoteHiddenLayer(
            target: ScenePresentationTarget,
            fadeStartTime: TimeInterval,
            fadeDuration: TimeInterval,
            at time: TimeInterval,
            shouldFreezeNewLayersForCurrentSuspension: Bool,
            isReduceMotionEnabled: Bool,
            isManualNavigationWhilePaused: Bool
        ) {
            installHiddenLayerIfNeeded(
                target: target, at: fadeStartTime,
                shouldFreezeNewLayersForCurrentSuspension: shouldFreezeNewLayersForCurrentSuspension,
                isReduceMotionEnabled: isReduceMotionEnabled,
                isManualNavigationWhilePaused: isManualNavigationWhilePaused
            )
            for index in layers.indices where layers[index].identity == target.identity {
                layers[index].role = .incoming
                layers[index].opacityAtFadeStart = 0
                layers[index].fadeDuration = fadeDuration
                if shouldFreezeNewLayersForCurrentSuspension {
                    layers[index].fadeStartTime = nil
                    layers[index].suspendedFadeDelay = max(0, fadeStartTime - time)
                    layers[index].motionClock = SceneActiveTimeClock(
                        accumulatedActiveTime: 0,
                        activeAnchorTime: nil
                    )
                } else {
                    layers[index].fadeStartTime = fadeStartTime
                    layers[index].suspendedFadeDelay = nil
                    layers[index].motionClock =
                        isManualNavigationWhilePaused
                        ? SceneActiveTimeClock(accumulatedActiveTime: 0, activeAnchorTime: nil)
                        : SceneActiveTimeClock(startedAt: fadeStartTime)
                }
                layers[index].isMotionEnabled =
                    !isReduceMotionEnabled && !isManualNavigationWhilePaused
                    && !shouldFreezeNewLayersForCurrentSuspension
                // A new presentation does not inherit the previous scene's Reduce Motion freeze.
                layers[index].isMotionFrozenByReduceMotion = false
                layers[index].isPresentationReady = true
            }
        }

        mutating func convertVisibleLayersToOutgoing(
            pacing: ScenePresentationPacingPolicy,
            at time: TimeInterval
        ) {
            materializeLayers(at: time)
            layers = layers.compactMap { layer in
                let opacity = layer.opacity(at: time)
                guard opacity > 0 else { return nil }
                var outgoing = layer
                outgoing.role = .outgoing
                outgoing.opacityAtFadeStart = opacity
                outgoing.fadeStartTime = time
                outgoing.fadeDuration = pacing.outgoingFadeDuration
                outgoing.suspendedFadeDelay = nil
                return outgoing
            }
        }

        mutating func materializeLayers(at time: TimeInterval) {
            layers = layers.compactMap { layer in
                let opacity = layer.opacity(at: time)
                guard opacity > 0 || layer.role != .outgoing else { return nil }
                var materialized = layer
                materialized.opacityAtFadeStart = opacity
                materialized.fadeStartTime = nil
                materialized.suspendedFadeDelay = nil
                if layer.role == .incoming,
                    layer.isPresentationReady,
                    opacity < 1
                {
                    materialized.fadeStartTime = time
                    materialized.opacityAtFadeStart = opacity
                    materialized.fadeDuration = max(
                        0, layer.fadeDuration - max(0, time - (layer.fadeStartTime ?? time)))
                }
                return materialized
            }
        }

        #if DEBUG
        /// The marked layer can differ from the reducer's current target during a manual hold.
        var lifecycleTimelineRaisedIdentityForTesting: ScenePresentationIdentity? {
            layers.first { $0.isRaisedForHold && $0.role == .incoming }?.identity
        }
        #endif

        /// When the photo raised out of an interrupted transition reaches full opacity, or nil once it has.
        func raisedHeldPhotoEnd(at time: TimeInterval) -> TimeInterval? {
            layers.compactMap { layer in
                guard layer.isRaisedForHold, layer.role == .incoming, layer.opacity(at: time) < 1,
                    let fadeStartTime = layer.fadeStartTime
                else { return nil }
                return fadeStartTime + layer.fadeDuration
            }.max()
        }

        mutating func finishRaisingHeldPhoto() {
            layers.removeAll { $0.role == .outgoing }
            for index in layers.indices where layers[index].isRaisedForHold && layers[index].role == .incoming {
                layers[index].opacityAtFadeStart = 1
                layers[index].fadeStartTime = nil
                layers[index].fadeDuration = 0
                layers[index].suspendedFadeDelay = nil
            }
        }

        /// An unseen incoming follows the latest Reduce Motion setting; once a seen photo is frozen it stays frozen,
        /// and turning the setting off does not restart it.

        mutating func reconcileReduceMotion(
            _ isEnabled: Bool,
            at time: TimeInterval,
            canResumeUnseenMotion: Bool
        ) {
            for index in layers.indices {
                if Self.isUnseenDelayedIncoming(layers[index], at: time) {
                    if isEnabled {
                        layers[index].motionClock.suspend(at: time)
                        layers[index].isMotionEnabled = false
                        layers[index].isMotionFrozenByReduceMotion = true
                    } else {
                        layers[index].isMotionFrozenByReduceMotion = false
                        layers[index].isMotionEnabled = true
                        if canResumeUnseenMotion,
                            let fadeStart = layers[index].fadeStartTime
                        {
                            layers[index].motionClock.resume(at: fadeStart)
                        }
                    }
                    continue
                }

                guard isEnabled, layers[index].isMotionEnabled else { continue }
                // A seen photo keeps its current sample and only freezes active time; new layers are still created per
                // isReduceMotionEnabled.
                layers[index].motionClock.suspend(at: time)
                layers[index].isMotionFrozenByReduceMotion = true
            }
        }

        /// An incoming that is not yet visible has no user-visible sample, so it must use identity like a future fade.
        private static func isUnseenDelayedIncoming(
            _ layer: ScenePresentationLayerState,
            at time: TimeInterval
        ) -> Bool {
            guard layer.role == .incoming, layer.opacity(at: time) == 0 else { return false }
            return layer.fadeStartTime.map { $0 > time } == true || layer.suspendedFadeDelay != nil
        }

        /// Pausing must save each layer's opacity progress so far and any incoming delay that has not started yet.
        mutating func freezeLayerFadeSamples(
            at time: TimeInterval
        ) {
            for index in layers.indices {
                guard let fadeStart = layers[index].fadeStartTime else { continue }
                let originalOpacity = layers[index].opacityAtFadeStart
                let originalDuration = layers[index].fadeDuration
                if time < fadeStart {
                    layers[index].suspendedFadeDelay = fadeStart - time
                    layers[index].fadeStartTime = nil
                    continue
                }

                let opacity = layers[index].opacity(at: time)
                layers[index].opacityAtFadeStart = opacity
                layers[index].fadeStartTime = nil
                layers[index].suspendedFadeDelay = nil
                switch layers[index].role {
                case .outgoing:
                    guard originalOpacity > 0 else { continue }
                    layers[index].fadeDuration = max(0, originalDuration * opacity / originalOpacity)
                case .incoming:
                    // A second freeze must keep the previous opacity speed; it must not shorten the already-shortened
                    // remaining duration again by the absolute opacity.
                    let remainingAmplitude = 1 - originalOpacity
                    guard remainingAmplitude > 0 else {
                        layers[index].fadeDuration = 0
                        continue
                    }
                    layers[index].fadeDuration = max(
                        0,
                        originalDuration * (1 - opacity) / remainingAmplitude
                    )
                case .stable:
                    break
                }
            }
        }

        /// Resume only rebuilds frozen fades; it does not make up for the paused time.
        mutating func resumeLayerFades(
            at time: TimeInterval,
            shouldResumeMotion: Bool,
            isReduceMotionEnabled: Bool
        ) {
            for index in layers.indices {
                let delay = layers[index].suspendedFadeDelay
                if let delay {
                    layers[index].fadeStartTime = time + delay
                    layers[index].suspendedFadeDelay = nil
                    if shouldResumeMotion,
                        layers[index].isMotionEnabled,
                        !isReduceMotionEnabled,
                        !layers[index].isMotionFrozenByReduceMotion
                    {
                        layers[index].motionClock.resume(at: time + delay)
                    }
                    continue
                }

                // A manual short crossfade that was not frozen still runs on the wall clock; resume must not move the
                // fade start to now, or the opacity would go backwards.

                let hasActiveFade = layers[index].fadeStartTime != nil

                if shouldResumeMotion,
                    layers[index].isMotionEnabled,
                    !isReduceMotionEnabled,
                    !layers[index].isMotionFrozenByReduceMotion
                {
                    layers[index].motionClock.resume(at: time)
                }
                guard !hasActiveFade else { continue }
                switch layers[index].role {
                case .outgoing where layers[index].opacityAtFadeStart > 0:
                    layers[index].fadeStartTime = time
                case .incoming where layers[index].isPresentationReady && layers[index].opacityAtFadeStart < 1:
                    layers[index].fadeStartTime = time
                case .stable, .outgoing, .incoming:
                    break
                }
            }
        }
    }
}
