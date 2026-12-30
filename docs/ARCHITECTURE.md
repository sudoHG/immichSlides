# Architecture

A map of the code for contributors and their coding agents. It tells you where things live, which types own which job, and what the domain words in code and tests mean. Source code and tests describe actual behavior; if this guide disagrees with them, the code wins and the guide should be fixed. Working rules are in [AGENTS.md](../AGENTS.md), test rules in [TESTING.md](TESTING.md).

## 1. Overview

immichSlides is a SwiftUI slideshow client for [Immich](https://immich.app) servers. It runs on iPhone, iPad and Apple TV from one multiplatform app target. The user connects to a server with a URL and an API key, chooses what to play (random photos from the whole library, or a filtered set of albums and people), and the app plays photos full screen. In the default display mode, SmartFill, one screen ("scene") can show one, two or three photos laid out so faces are not cropped. The alternative, single photo mode, shows one photo per scene. Both modes use the same scene lifecycle, fades and slow motion ("Ken Burns" style) animation.

### Main user flows

The root flow is `ContentView` with `AppFlowStateMachine` and `AppRoute` (`firstBoot`, `modeSelection`, `filterSummary`, `slideshow`).

1. **First boot / server config.** No saved server → `FirstBootView` hosts `ServerConfigFormView`. `ImmichServer.testConnection` probes the server; a successful save writes the API key to the Keychain first, then the URL (`ImmichServer.save`).
   `SettingsServerViewModel` appends localized URL, API key and reachability guidance after connection-test errors, including input validation errors. Save errors retain their existing messages.
2. **Mode selection.** `ModeSelectionView` offers `SlideMode.random` (go straight to playback) or `SlideMode.filtered` (go to the filter summary).
3. **Filter summary.** `FilterSummaryView` shows the current `FilterSelection` and leads to `AlbumFilterView` / `PersonFilterView`. "Start" calls `SlideShowViewModel.preparePlaybackSourceForPresentation(to:)` with `FilterViewModel.playbackSource` (`.filtered(selection)`) and switches to the slideshow route without waiting for the pool.
4. **Slideshow.** `SlideShowView` forwards to `SlideShowViewIOS` or `SlideShowViewTV`, both driven by the shared `SlideShowViewModel`. On a cold launch with a saved server the app goes straight here, using the saved default mode (`ContentView.initialPlaybackSourceForColdLaunch`).
5. **Settings.** Opened from the slideshow control bar. `SettingsView` forwards to `SettingsViewIOS` / `SettingsViewTV`; sections are listed in `SettingSelection` (playback, access protection, server, cache, about). Playback settings are the `PlaybackSettings` value, persisted by `PlaybackSettingsStore` and edited through `PlaybackSettingsViewModel`. Changing an existing server's URL or API key synchronously posts `.serverConfigurationWillChange` on the main actor before reloading the API configuration. Playback discards its old pool, presentation, history and pending work, and switches to random. The save clears stale filters and persists random as the default mode, including when playback was filtered, so cold launch uses the new server's library. `.serverConfigurationDidChange` refreshes the root server and filter picker state after the shared caches reset. `ContentPlaybackCoordinator`, owned by `ContentView`, owns the root `AppFlowStateMachine` used by both navigation and the server-change observer. It starts the first preload on this event when the root route is slideshow, even if Settings already closed before the save finished. Settings dismissal joins the first preload before refreshing a cache-cleared photo; it does not route to mode selection. Saving the same configuration preserves the session, filters and default mode. A first save with no previous server clears filters, resets download and SoloVision caches and emits did-change as on first setup; it skips will-change and the default-mode rewrite, so onboarding does not restart playback. Source switches load through the owned first-preload task. Source invalidation cancels that task and the owned refill before API reconfiguration; resolver rounds and Vision candidates check cancellation after suspensions and before starting further requests. Requests already sent to the old server may finish, but these cancelled loads cannot start requests with old person/asset IDs or combine an old preview URL with the new key.
6. **Access protection (PIN).** When enabled, opening settings from the slideshow requires a 6-digit PIN (`PinEntrySheetView`), and the onboarding back paths are hidden. `AccessProtectionStore` stores one Keychain item (`pinRecord`): version byte 1, the 16-byte salt, then the 32-byte SHA-256 hash. Saves update that item without deleting its previous value first. Legacy `pinHash` and `pinSalt` items remain readable until the first successful save commits the new record, then are removed best-effort. A present new record takes precedence even if legacy cleanup failed; malformed or unreadable new material never falls back to stale legacy items. `AccessProtectionViewModel` enables, disables and changes the PIN. If the flag is on but usable Keychain material is missing, `isRecoveryNeeded` offers the existing reset, which clears both formats and disables protection.

## 2. Module map

| Path | What belongs there |
|---|---|
| `immichSlides/Shared/Model/` | All non-view logic for both platforms: API client and models, stores, view models, playback pool, SmartFill planner, playback session engine and scene presentation reducer, motion math, image download and cache. |
| `immichSlides/Shared/Core/` | Shared screen entry points (`ContentView`, `SlideShowView`, `SettingsView`, `FilterSummaryView`, …). Many only switch between the iOS and tvOS screen with `#if os(tvOS)`. |
| `immichSlides/Shared/Component/` | Reusable views and view-level helpers used by both platforms: scene renderers (`SmartFillSceneView`, `SlideItemView`), `ExifInfoView`, `SlidePlaybackLoadingView`, `SceneVisibleFrameReporter`, `PlatformCompat`, `ViewLayoutTraits`. |
| `immichSlides/iOS/Core/`, `iOS/Component/` | iPhone/iPad screens and components (suffix `IOS`), app entry `immichSlidesApp_iOS.swift`. |
| `immichSlides/tvOS/Core/`, `tvOS/Component/`, `tvOS/Model/` | Apple TV screens, focus and remote handling (suffix `TV` / `TVOS`, `TV` prefix for some components), tvOS-only view models, app entry `immichSlidesApp_tvOS.swift`. |
| `Config/` | `env.example.xcconfig` and `Debug.xcconfig`. The optional, git-ignored `env.xcconfig` is included by `Debug.xcconfig`, which is referenced only by Debug configurations. |
| `immichSlides/Localizable.xcstrings` | Every user-visible string. |
| `immichSlidesTests/` | Unit tests (Swift Testing). Files with `Live` in the name (for example `PlaybackPoolResolverLiveIntegrationTests`) need a real server and skip without one. |
| `immichSlidesUITests/` | Smoke flows (XCTest) plus manual App Store screenshot tooling. PR CI compiles this scheme testable but runs no UI tests; the nightly runs smoke. |
| `TestSupport/` | Shared unit/UI helpers, public fixture inputs, waits and first-failure capture. Never used by production code. |
| `scripts/` | Test runners, lint and release checks, localization tools, privacy gate. Most scripts have a matching `test_*.py`. |

Target membership: the app is one Xcode target built for iOS and tvOS, using synchronized folders. Files under `iOS/` and `tvOS/` are kept to their platform by per-file platform filters in the project (a few use a file-wide `#if os(...)` instead). A new file in those folders builds for both platforms until you set its filter, so check it and state it in your report. Every other file in the folder is compiled or copied into the app bundle, so keep notes, backups and scratch files outside `immichSlides/`. The target's membership exceptions keep two files out of automatic membership: `Info.plist` (read through the `INFOPLIST_FILE` build setting) and `PrivacyInfo.xcprivacy` (bundled through its own file reference). Local build configuration lives in the repository-root `Config/`, outside the app folder. `scripts/check_release_guards.py` fails if any file in a `Config/` folder or any `.xcconfig` file (including backups such as `env.xcconfig.bak`) sits inside `immichSlides/`, even when it is listed as an exception, if a stale config exception remains in the app target, or if an `.xcconfig` is added to a build phase.

### Where does new code go?

- **New setting.** Add a field to `PlaybackSettings` (in `ImmichModels.swift`) with a default and a `decodeIfPresent` fallback so old saved data still loads. Edit it through `PlaybackSettingsViewModel`; `SlideShowViewModel` picks up changes from the `.playbackSettingsDidChange` notification. Add the UI in both `SettingsView+Sections.swift` (iOS) and the matching `SettingsViewTV+*Pages.swift` file (tvOS). Strings go into `Localizable.xcstrings`.
- **New Immich API call.** Add a method on `ImmichAPIService` and the Codable types in `ImmichModels.swift` / `ImmichTypes.swift`. Authenticated image requests go through `ImmichRequestModifier` / `ImmichHTTPHeaders`. Views never call the API; a view model, store or resolver does.
- **New playback behavior.** Decide which layer owns it:
  - which photos are eligible: `PlaybackPoolResolver`
  - source generation, ordered candidates and loading status: `PlaybackPoolLoader`
  - candidate traversal, selection reservations and planning context: `PlaybackCandidateProgression`
  - how photos are grouped and cropped on one screen: `PlaybackSmartFillPlanner` / `PlaybackSmartFillLayoutPolicy`
  - when scenes change, fade, pause or retry: the reducer in `PlaybackSessionEngine+ScenePresentationState.swift`; its private layer timeline owns fade and motion samples, its private attempt ledger owns readiness and attempt accounting, and its presentation values remain in `ScenePresentationTypes.swift`
  - motion inside a scene: `SceneAnimationProfile`, `MotionTransformResolver` and related `Motion*` types
  - navigation and retained Previous/Redo history: `PlaybackSessionOwner`; it forwards the engine's session identity, while `PlaybackPoolLoader` and the facade validate and record applied load identities
  - wiring it together: `SlideShowViewModel`

  Keep pure logic in `nonisolated` value types so it can be unit tested without the UI.
- **New platform-specific UI.** Put the screen in `iOS/Core` or `tvOS/Core` with the platform suffix, and keep the shared entry in `Shared/Core` as a thin `#if os(...)` switch. tvOS focus code stays in `tvOS/`. Put platform branches for colors and modifiers in `PlatformCompat`, and device and size-class checks in `ViewLayoutTraits`. Don't put them inline in shared views.
- **New test helper.** Helpers used by one unit test file stay in that file. Helpers shared across unit tests go next to them in `immichSlidesTests/` (for example `AsyncTestWait.swift`). Helpers shared by unit and UI tests go in `TestSupport/`. Production hooks for tests end in `ForTesting` and are usually inside `#if DEBUG`.

## 3. Key types

| Type | File | Responsibility |
|---|---|---|
| `ImmichServer` | `Shared/Model/immichServer.swift` | Server URL and API key: validate, test connection, save (Keychain + UserDefaults), load. |
| `ImmichAPIService` | `Shared/Model/ImmichAPIService.swift` | Singleton HTTP client: albums, people, person asset counts, random assets, asset by id, faces of an asset, thumbnail URLs. |
| `AssetFaceBoxService` | `Shared/Model/AssetFaceBoxService.swift` | Looks up face boxes with `GET /faces` for photos that Immich 3 or later sent without them, with bounded concurrency and time. `PlaybackPoolLoader` waits briefly for the photos of the first scenes and tops up the rest of the pool beside playback. Never asks when the server sent the boxes. |
| `ContentPlaybackCoordinator` | `Shared/Model/ContentPlaybackCoordinator.swift` | Own the root slideshow view model, join playback on Settings dismissal, and restart the active slideshow on a completed server-change event. |
| `FilterViewModel`, `FilterSelectionStore` | `Shared/Model/` | Album and people lists for the filter screens; persist the user's `FilterSelection`. The view model accepts `FilterSelectionStoring` and `FilterAPIService` for isolated tests, defaulting to the existing UserDefaults store and shared API client. |
| `PlaybackPoolResolver` | `Shared/Model/PlaybackPoolResolver.swift` | Turns a `FilterSelection` into a list of `Asset`s (the playback pool). Splits a request budget across album and person rules, deduplicates, and keeps a recently played cooling list. |
| `PlaybackPoolLoader` | `Shared/Model/SlideShowViewModel.swift` (file-private type) | Privately owns the playback source, integer source generation, ordered pool, initial-load identities and refill request ownership. Acquires uncommitted results, validates supplied session values, and directs synchronous loading publications without storing duplicate loading flags. |
| `PlaybackCandidateProgression` | `Shared/Model/PlaybackCandidateProgression.swift` | Privately owns candidate traversal and reservations, the refill-resume marker, surface/protection context and replan fingerprint, prepared-refresh generation/task, lookahead computation tasks and unstamped proposals. Receives pool/source values and selection/acceptance commands; returns planning completions and eligible proposals without owning the engine or publishing state. |
| `SoloVisionPoolFilter`, `VisionFaceAuditService` | `Shared/Model/` | For solo-only person rules, re-checks candidates on device with Vision and keeps photos with exactly one face. |
| `PlaybackSmartFillPlanner` | `Shared/Model/PlaybackSmartFillPlanner.swift` | Pure, synchronous planner. From candidate summaries, surface size and protection snapshot, chooses a single, double or triple layout with crop rects, or a fallback with a reason. No network, cache or SwiftUI. |
| `SmartFillPreparedPlanBuilder` | `Shared/Model/PlaybackSmartFillTypes.swift` | Runs the planner on a captured `SmartFillPreparedPlanRequest` off the main actor and returns a `SmartFillPreparedPlanResult`. Both prepared and synchronous planning use the pure `nonisolated` `PlaybackSmartFillSceneReadback.fromPlannerResult` conversion. |
| `PlaybackScene`, `PhotoSlot` | `Shared/Model/PlaybackScene.swift` | What one screen shows: slots (asset + planning snapshot), fallback reason, protection snapshot, SmartFill readback. |
| `PlaybackSessionOwner` | `Shared/Model/PlaybackSessionOwner.swift` | Privately coordinates the engine, retained `PlaybackHistoryLedger` and pending navigation commits. Accepts navigation and visibility commands and forwards reducer events, publish-timing annotations, prepared-ring installation, protection snapshots, invalidation and resets. Exposes immutable scene, preparation, engine session-identity and history projections. Views use the facade; release guards enforce that boundary. |
| `PlaybackSessionEngine` | `Shared/Model/PlaybackSessionEngine.swift` | Pure state for one playback session: scene list, current index, pending transition, prepared scene ring, and the `ScenePresentationState`. |
| `ScenePresentationState` (reducer) | `Shared/Model/PlaybackSessionEngine+ScenePresentationState.swift` | The only presentation policy owner: phases, targets, hold/transition decisions, retry admission and continuation, pause and background suspension, Reduce Motion, visible history and deadlines. Takes `ScenePresentationEvent`s and returns `ScenePresentationEffect`s. |
| `ScenePresentationLayerTimeline` (private value) | Same reducer file | Owns the ordered layers, opacity/fade sampling, layer motion clocks, freeze/resume mechanics and immutable render-layer snapshots. Executes synchronous reducer decisions without owning phases, targets, suspension reasons or effects. |
| `ScenePresentationAttemptLedger` (private value) | Same reducer file | Owns target readiness, ordered attempt records, attempt numbering, outcomes, failed-outcome counts, source lookup and summaries. The reducer decides whether to retry, replace an automatic target or continue a manual direction. |
| `ManualPendingPresentationRestore` (private value) | Nested in the reducer, same file | Captures and restores the rollback subset for a cancelled manual hold, reconciles live-held motion and Reduce Motion, and preserves accumulated attempts and current suspension state. |
| `ScenePresentationEffect` | `Shared/Model/ScenePresentationEffect.swift` | Commands the reducer emits (`plan`, `download`, `retry`, `loadMore`, `scheduleWakeUp`, `cancelWakeUp`, `cancel`, …). Planning carries an explicit purpose and demand tag. Plain values, no tasks. |
| `ScenePresentationWakeUpScheduler` | `Shared/Model/ScenePresentationWakeUpScheduler.swift` | Owns the private wake-up task and generation/deadline key. Executes schedule, matching cancellation and reset through an injected clock and sleeper, delivering one tagged event synchronously after the sleep. |
| `ScenePresentationEffectExecutor` | `Shared/Model/ScenePresentationEffectExecutor.swift` | Privately owns cancellable effect operations, the renderer barrier, prepared/lookahead image-preload tasks, surface activation delay and startup tasks. Executes reducer commands through image-loading and pool interfaces; returns an identity-tagged download completion handle and forwards navigation and wake-up commands synchronously. |
| `ScenePresentationPrerenderBarrier` | `Shared/Model/ScenePresentationPrerenderBarrier.swift` | Tracks when every renderer of a hidden incoming scene has decoded. Decoded does not mean seen. |
| `SceneVisibleFrameReporter` | `Shared/Component/SceneVisibleFrameReporter.swift` | Reports a scene as visible only on the display tick after its render transaction completes. That report is what commits history. |
| `SlideShowViewModel` | `Shared/Model/SlideShowViewModel.swift` | `@MainActor` facade for playback. Delegates pool loading, candidate progression, session navigation and effect execution, supplies image-loading adapters and session values, and publishes render state to the platform views. |
| `SlideShowViewModel` settings application | `Shared/Model/SlideShowViewModel+SettingsApplication.swift` | Shared settings/source refresh; platform adapters supply synchronous EXIF and debug-overlay visibility setters. |
| `PlaybackRuntimeEvidenceRecorder` | `Shared/Model/PlaybackRuntimeEvidenceRecorder.swift` | Owns startup timestamps and first-plan metrics, pending action timestamps, presentation counters, Debug frame accumulation and the Debug sequence recorder. Observes supplied values and exposes immutable startup snapshots and serialized summaries; never owns the engine or changes playback. |
| `AssetsDownloadManager` | `Shared/Model/AssetsDownloadManager.swift` | `@MainActor` singleton around SDWebImage. Loads and preloads images by `(assetId, ThumbnailSize)` with high/low priority, merges duplicate in-flight requests, tracks readiness and clears caches. `PlaybackImageCachePolicy` sets memory cache limits. |
| `SmartFillSceneView`, `SlideItemView` | `Shared/Component/` | Render a scene. `SmartFillSceneView` lays out planner slots; it uses `SlideItemView` (single photo, legacy renderer) when a scene has no SmartFill readback, or is a fallback without a motion context. |
| `ExifInfoView`, `ExifForegroundAnalyzer` | `Shared/Component/` | EXIF overlay (camera, exposure, date, place) and choosing a readable text tone against the photo behind it. |
| `PlaybackSettingsStore`, `AccessProtectionStore` | `Shared/Model/` | Persistence for playback settings (UserDefaults JSON) and PIN protection (flag in UserDefaults, PIN hash in Keychain). |
| `SettingsPromptStore` | `Shared/Core/SettingsView.swift` | Observable prompt state shared by settings detail pages, including blocked-mode and cache-clear alerts. |
| `SettingsAccessCoordinator` | `Shared/Model/AccessProtectionViewModel.swift` | PIN sheet and recovery state for opening Settings on both platforms; uses `AccessProtectionStoring`, defaulting to the existing `AccessProtectionStore`. |
| `PlatformCompat`, `ViewLayoutTraits` | `Shared/Component/` | Platform branches for colors, view modifiers, tvOS focus helpers and debug switches; device and size-class checks. |

### Facade files and publication

Large implementations use adjacent `TypeName+Topic.swift` extensions. `SlideShowViewModel.swift` contains the facade's stored state, initializer, source and image-loading adapters, initial preload orchestration, synchronous planning, settings writes and publication coordination. `+Navigation`, `+Planning`, `+ScenePresentation`, `+RuntimeEvidence` and `+SettingsApplication` contain navigation, prepared planning, presentation readbacks and remaining event adapters, evidence, and settings-impact coordination; `+PlaybackReadiness` contains refill eligibility and image-readiness queries. The file-private pool loader and its private synchronous update adapter share the primary file with the published projections. Initial-load identity validation, pool-update helpers and image-load helpers used only there are private. Cross-file facade adapters remain internal; collaborator storage stays with its owner. The release guard forbids platform and shared views from accessing the session owner, candidate progression, effect executor, runtime evidence recorder or wake-up scheduler directly.

Published playback facts have no internal setter: `assets`, `currentIndex`, `targetIndex`, `targetTransitionToken`, `isLoading`, `isLoadingMore`, `emptyPlaybackMessage`, `scenePresentationRevision`, `autoPlayRecoveryMessage` and `didFirstPreload` are `@Published private(set)`. Debug-only cache-persistence and Vision-audit projections also have private setters. `publishPlaybackPosition` and `publishScenePresentationChange` are private, with their calling adapters in the primary file. The display mode, last executed automatic planning request and Debug planning counters also have private setters there. `maxAssetCount`, `isAutoPlay` and `autoPlayInterval` are configuration inputs, not playback-fact readbacks. Production changes to `isAutoPlay` go through `toggleAutoPlayFromUserInteraction` or `applyPlaybackSettings`; its internal setter remains only for tests and Debug fixtures.

`PlaybackSmartFillPlanner` separates search, evaluation, geometry and readback. `AssetsDownloadManager+Diagnostics.swift` holds Debug diagnostics, while `SDWebImageAsyncBridge.swift` owns the callback bridge. `ImmichServer` separates connection probes and test configuration; persistence and Keychain operations remain in `immichServer.swift`. Runtime manifest validation lives in `PlaybackRuntimeEvidenceManifest.swift`, and scene QA in `PlaybackScene+RuntimeQA.swift`, behind their Debug guards.

### Runtime evidence

`ReduceMotionEvidenceProbe` is a retained read-only DEBUG view on both platforms. With
`PlatformCompat.reduceMotionEvidenceDirectoryForTesting` enabled, it records UIKit
state/notifications and SwiftUI's Reduce Motion environment in `motion-app-evidence.json`.
It never writes preferences or feeds playback state; the existing platform views
remain the reducer's Reduce Motion source. Its legacy host handshake was retired.
The evidence-directory key is exempt from Debug XCTest-mode detection, so enabling
this probe preserves the normal Keychain and Info.plist configuration paths.

The separate DEBUG-only `PlaybackLifecycleTimeline` observes lifecycle receipts
and committed render ticks. It writes sparse JSONL into an explicitly supplied
host evidence directory through `PlatformCompat`,
with launch/case nonces and contiguous sequence numbers. Its render observer
reuses the scene visibility transaction-completion and next-display-tick boundary;
it never delivers reducer events or changes playback clocks. All photo identities
are hashed. Shared target membership includes iOS and tvOS; the recorder and its
observer compile out of Release. Legacy timing suites were retired; retaining
the observer does not establish current UI coverage.
Launch configuration and scene/asset hashes are cached; request changes refresh a
cached challenge through directory notifications. Render ticks perform no request
file reads, and numeric layer comparisons defer fingerprint hashing to sparse events.

Evidence observations are synchronous, including query-time samples. The facade's navigation and evidence adapters supply clock samples and download records; scene publication timing annotations consume immutable action timestamps from `PlaybackRuntimeEvidenceRecorder`. Reading the startup summary can record missing readiness milestones, with one clock sample per newly recorded phase; reading the presentation probe accumulates Debug frame evidence from an immutable render snapshot, motion progress and history count. The readiness metric allows pending or failed slots after a ready slot has been observed. Startup reset clears only startup evidence, presentation reset clears only decode/readiness counters and history flags, and action reset clears only pending action timings; sequence history and frame accumulation survive these resets. The recorder does not access the download manager, Vision auditing or the engine itself. Sequence output delegates clock sampling, redaction, JSONL limits and serialization to `PlaybackSequenceDebugRecorder`; the facade owns Debug enablement and the OSLog path.

On iOS, the Debug SmartFill rendered-slot summary reads leaf frame preferences directly inside the rendering `TimelineView` with `overlayPreferenceValue`. The asynchronous `onPreferenceChange` state remains a trace-collection input, but does not supply the frame summary. Paused UI checks read the presentation probe and rendered-slot labels from one accessibility snapshot that confirms `playbackPaused=true`.

SmartFill surface changes reframe the current presentation through `PlaybackSessionOwner`'s bounded scene projections. The planner reuses the displayed assets and slot identities and recomputes source crops against the live slot aspect. Single-slot scenes retain their layout. Multi-slot scenes first try the original layout if the new policy permits it, followed by permitted layouts with the same slot count. Every alternate layout passes the existing crop, face/subject, overlay, readability and pixel checks. If none can represent the fixed assets, the projection keeps the original normalized layout even if the new policy disallows it, and refreshes its protection-aware crops; `surfaceReflow=retained-layout-unrepresentable` and the per-slot crop/protection diagnostics report the unresolved constraints. A portrait-composed single photo can therefore show only a central band of about 25% in landscape, while an unrepresentable protected multi-slot scene can keep thin stacked strips; these effects persist until the next photo. Hogan reviewed the before/after screenshots and accepted both boundaries under option A on 2026-10-23. Legal reflows report `surfaceReflow=accepted`. This does not change the display mode or introduce a new fallback. Slot selection-quality annotations retain their selection-time meaning. `currentAssetDisposition` and `currentAssetAbsentReason` retain the original navigation candidate's identity, including an auxiliary slot; its area, crop retention, coverage, protection and visible-quality evidence are recomputed for that slot's live geometry. Publication timestamps survive in both the readback and QA summary. Surface/policy/layout reason codes and QA fields `evaluationCount`, `rejects`, `rejectedLayoutReasonTopList` and `rejectedLayoutDiagnostics` describe the reflow search; `rotationStart*` and `candidateWindow*` retain their selection-time values. Projected per-slot QA summaries are a compact geometry/protection readback rather than the full selection summary. Candidate normalization is shared with the prepared planner. The pre-existing first-screen path still uses `FaceBoxGeometry` and its own candidate-reference summary, so its normalized protection rectangles can differ slightly from prepared planning and reflow. The scene-to-slot assembly reads immutable App assets on the main actor; the existing geometry/evaluation kernels remain pure and nonisolated.

The projection leaves the engine's scenes and retained history recipes unchanged, including Previous/Redo boundaries, and never sends a presentation event or replaces a target. Accepted presentation identities, active-time clocks, remaining intervals and suspension reasons survive the projection. The existing future-protection update can still cancel an unaccepted pending navigation and replace its navigation token when its protection snapshot changes. History replay projects its retained recipe onto the current surface. Each slot retains its original crop for motion seeding, preserving zoom direction and progress. Pan direction follows the new focal placement and coverage limits, so a focal point moving across the slot centre can change pan direction during the unavoidable reframe; only zoom direction is frozen. Prepared-ring invalidation and future protection retain their existing ownership. Recipes already planned for the live surface bypass the projection cache, including unchanged tvOS scenes. Cache hits validate the source readback, surface, protection, slot identity, planning and motion seed. Protection-only updates retain cached projections until the next surface change; an evicted recipe projected again uses the latest protection snapshot. Count and asset-ID queries read unprojected recipes. All reflow code belongs to the synchronized `Shared/` target on iOS and tvOS.

### Pool loading and source identity

The private pool adapter in `SlideShowViewModel.swift` supplies immutable session values from `PlaybackSessionOwner` before acquisition and again before application; the loader never queries the engine or stores a live session-context copy. After applying a successful initial replacement, the facade explicitly records the applied identity with the post-reset session values at that same synchronous point. Initial results validate source generation, source summary, session ID and scene ID; refill results deliberately omit scene ID so navigation within a session does not discard them. Initial preload receives an opaque read-only identity from the facade. Random and filtered acquisition, failure handling and source-specific evidence remain separate. Their validated successful refills share the loader's private `appendRefillAssets` mutation, which returns an explicit `Update.refillFinished` for application after the existing loading and result-evidence writes.

The loader owns the ordered pool, while `SlideShowViewModel.assets`, `isLoading`, `isLoadingMore` and `emptyPlaybackMessage` remain synchronous `@Published private(set)` projections. The only stored loading booleans are those facade projections; the loader owns their transitions and refill cleanup identity, and the private adapter applies every requested publication, including repeated values. Application preserves separate append and trim emissions: append, filtered-only cursor resume against the untrimmed pool, empty-message update, cache eviction, prefix removal, cursor adjustment and engine readback. Trim observations use a separate required non-escaping callback, so a generic update callback alone cannot apply a refill. Loading and evidence writes remain at their original points. No callback is deferred or moved to another task. The existing published `maxAssetCount` setting synchronizes the loader's capacity via `didSet`; its declaration documents that initialization must supply the same value to both because property observers do not run during `init`. Both types join both platforms through the synchronized `Shared/` folder; Debug fixture commands change only the corresponding pool or loading value and are covered by the release guard. `overwritePlaybackPoolWithoutResetForTesting` deliberately preserves the session and cursor, unlike the full-reset `replacePlaybackAssetsForTesting` command.

### Settings and platform integration

`FilterViewModel.canStartPlayback` owns the nonempty-selection decision used by both filter summary views. It reads the same selection as the former view-local expression; the views retain their existing button, focus and action bindings.
`FilterViewModel.playbackSource` wraps that current selection in `.filtered` for both `ContentView` Start callbacks. The summary forwards its same view model's selection synchronously, so this keeps the existing source and presentation order.

`SettingsPromptStore.selectDefaultPlaybackMode` applies the Settings action and rejects filtered mode when the selection is empty. `AccessProtectionViewModel` accepts the same store interface as `SettingsAccessCoordinator`; tests drive `AccessProtectionStore` with isolated defaults and an `AccessProtectionKeychainStoring` backend whose reads, writes and deletes operate per item and can fail independently. Real Keychain writes remain a separate device check; simulator UI-test PIN storage still uses its existing UserDefaults path. `ImmichServer.tryToSaveServerConfig` accepts an optional connection session and save action for hermetic interface tests; its defaults still probe HTTP before saving through the existing Keychain and UserDefaults path. `SettingsServerViewModel.testConnection` returns its existing task so callers can await completion without polling.

The iOS and tvOS slideshow views keep their property wrappers in the primary declarations and place diagnostics, rendering and EXIF methods in platform-filtered extensions. tvOS settings server/cache, About/licenses and bundled privacy pages have separate extension files; their focus state remains owned by `SettingsViewTV`.

Both slideshow views own a `PlaybackControlsState` through `StateObject`. It holds control-bar and entry-hint visibility, the shared hint eligibility decision and the cancellable auto-hide task; each view supplies the delay. Its injected sleep defaults to `Task.sleep`; unit tests advance a controlled clock, including late completion after cancellation. The views retain their event order, animations, focus handling and iOS Debug timing overrides. `PlaybackEntryHintStore` accepts isolated defaults while continuing to use standard defaults and the existing persisted key by default. Both types belong to the synchronized `Shared/` folder on iOS and tvOS.

The tvOS album and person filter pages make each card row and the top bar separate focus sections. The top-bar section bridges horizontal gaps between the cards and its buttons, so moving Up from any first-row card reaches the top bar even when no button sits directly above it, such as the centred partial row on the person page.

`SlideShowViewModel+SettingsApplication.swift` owns the settings refresh run on slideshow entry and on `UserDefaults.didChangeNotification`. The platform EXIF adapters supply synchronous visibility setters. The refresh applies the view model's playback settings, reads the presentation settings, updates EXIF then debug-overlay visibility, decides whether the source changed, and schedules an asynchronous source switch only when needed. Cold-launch source selection stays in `ContentView.initialPlaybackSourceForColdLaunch()`. This extension has no stored state and joins both platforms through the app's synchronized `Shared/` folder.

Playback QA strings, overlay download metrics, ViewModel injection hooks and diagnostic Vision state compile only in Debug. Their numeric runtime timing records, ordinary download logs and the Vision service used by solo-person filtering remain available in Release. UI-test preparation, hint suppression, reset and contract-probe switches are owned by `PlatformCompat`; focus marker exposure uses `shouldExposeUITestProbes` without changing tvOS focus routing. Release smoke flows launch through the real UI with no `UI_TEST_*` overrides.

### Presentation policy and private values

The reducer's `ScenePresentationLayerTimeline` is co-located with it so the value type and its layer storage stay private. The reducer chooses when to hold, transition, settle, suspend or resume, and passes the timing and motion conditions into synchronous timeline operations. The timeline derives each layer's motion start and enablement from those supplied conditions and owns its independent motion clock. The reducer keeps the stable-visible clock for the scene-level active time reported in snapshots, also used to recompute the stable deadline after a cancelled hold. The opaque manual restoration value carries a copy of the timeline. Restoration policy stays inside the reducer type, including its nested restoration value; event/effect order and the frozen planning interface remain reducer responsibilities.

The co-located private `ScenePresentationAttemptLedger` registers readiness and ordered attempts together, and exposes read-only records and summaries through the reducer's existing projections. Attempt numbering, outcome updates and source lookup share the generation plus private-identifier match. Cancellation marks the last pending attempt without changing readiness. The retry-admission count includes only `.failed` outcomes; the summary's failed-attempt count also includes `.exhausted` outcomes. The reducer retains stale-event admission, the retry-limit comparison, automatic replacement versus manual-direction continuation, and explicit planning-demand retirement outside attempt bookkeeping. The ledger owns no planning state and emits no effects.

The reducer's private `ManualPendingPresentationRestore` owns capture, application, raised-hold resolution and Reduce Motion reconciliation behind operations; only its current and pending target mappings remain readable for engine retention and the reducer's hold bookkeeping. Its rollback subset includes phase, targets, readiness, timeline, stable clock, grace deadline, transition kind and pending completion, relative wake-up, and both manual-navigation/static policy flags. Applying it returns a live-held or frozen continuation for the reducer to resume fades, restart preparation and schedule wake-ups. A live held photo keeps its progressing timeline and stable clock; a frozen presentation restores their captured samples. Readiness rolls back while accumulated attempts survive, and restarting the restored target appends another attempt. Current suspension reasons, Reduce Motion, interval template, history, diagnostics, planning demand and request sequence stay live. Demand retirement remains outside restoration, including the documented stale-hold behavior below.

### Data flow: "play the next scene"

1. **Deadline.** When a scene becomes stable, the reducer emits `scheduleWakeUp`. `SlideShowViewModel.executeScenePresentationEffects` delegates to `ScenePresentationWakeUpScheduler`, which sleeps until the deadline and delivers `.wakeUp` with the current clock time through the facade's callback. The facade synchronously reduces it, producing a `.plan` effect.
2. **Choose the scene.** For `.plan`, or for a manual `requestNextScene()`, the view model coordinates planning with session-owner navigation commands:
   - replays the redo entry from `PlaybackHistoryLedger`
   - consumes the prepared next scene from the engine's `PlaybackPreparedSceneRing`
   - plans a SmartFill scene from the candidate cursor
   - builds a single photo scene

   The session owner asks its private engine to record a `PlaybackSessionTransition` and pairs it with a private retained-history commit (append tail or move cursor).
3. **Start presenting.** `beginPendingScenePresentationIfNeeded` captures the pending candidate reservation, then calls `PlaybackSessionOwner.beginScenePresentation`, which accepts through its private engine and reports whether a new tail scene was appended. On successful transition acceptance, the view model records publication timing and synchronously applies the reservation through `PlaybackCandidateProgression`: displayed IDs advance, and a newly appended tail scene advances the candidate cursor. It then installs a ready lookahead proposal (`applySmartFillMotionLookaheadPreparedPlanIfReady`); otherwise, it refreshes the prepared ring in the background (`refreshPreparedSmartFillSceneRingIfPossible`). Next, it starts the renderer barrier and executes the reducer's effects (`download` and wake-ups).
4. **Download.** The executor runs the `download` effect in a `@MainActor` task keyed by the target's generation. The facade's image-loading adapters call `AssetsDownloadManager.loadPhoto` for each slot, then the executor requests candidate-window and playback-window preloading in order. Whether the scene is initial is sampled when the task starts. A retry rebuilds the barrier before replacing the download and does not run window preloads.
5. **Decode.** The platform view renders the incoming scene as a hidden layer. Each renderer reports decoded or failed through `rendererDecoded` / `rendererFailed`. When the barrier is complete, the reducer marks the target ready and starts the transition: outgoing fade, incoming delay, incoming fade. If the target is not ready at the deadline, the current photo stays up for a grace period, then a loading transition shows. Failed targets are retried up to a limit.
6. **Visible.** `SceneVisibleFrameReporterModifier` calls `onSceneBecameVisible` for eligible stable or incoming scene roots; platform views forward it to `SlideShowViewModel.incomingBecameVisible`. The session owner reduces the visibility event, synchronously reports its effects and first-display evidence to the facade, then commits the scene to its retained ledger only if the reducer history grew. The facade asks for more pool assets if the pool is running low (`loadMore`). Candidate progression already advanced at successful transition acceptance.

Platform views only forward system events (scene phase, Reduce Motion, remote/touch input) to the view model and draw the `SceneRenderSnapshot` they get back. They hold no playback state machine of their own.

### Wake-ups and effect execution

The wake-up scheduler receives only generation/deadline values and injected functions; it does not hold
the engine or decide deadlines. Duplicate keys keep the existing task. Replacement, matching generation
cancellation and reset cancel the owned task; both task cancellation and key matching reject late
completions, including a cancelled task whose key has since been reused. Delay is sampled synchronously
when scheduled, clamped to zero and rounded upward to nanoseconds. Completion clears the key and task
before sampling the current time and delivering the tagged event. The facade reduces that event and
executes its effects in the same main-actor turn, with no added task or actor hop on publication paths.
The scheduler cancels its remaining task on release. Existing Debug virtual-time facade tests retain
their explicit manual wake at the deadline; the scheduler's own controllable-sleeper coverage exercises
the real task. Both platforms include the scheduler through the synchronized `Shared/` folder.

The effect executor receives scenes and full presentation identities as values. Its image-loading
adapters retain the existing per-slot size/priority order, readiness checks and diagnostic observation
points; pool refill still goes through the facade's identity-validating loader interface. The executor
forwards planning, navigation and scheduler commands inline, so the facade's effect-array order and
publication points are unchanged. It never accepts transitions or commits visible history. The barrier
keeps full renderer attempt identities and emits readiness only when every expected slot decodes;
renderer callbacks and facade evidence sampling stay synchronous.

Each started download or retry stores a private `DownloadCompletion` for that operation and target
identity in the executor. Its read-only lookup supplies the receipt to startup or surface activation
only when the current/pending identity matches; cancel and presentation reset clear it in the executor.
`waitForDownloads()` waits for that operation, including its post-transition preloads, and
does not imply renderer readiness or visibility. Startup reads this operation-specific receipt;
the effect-task dictionary is private. Concurrent first-preload callers join the
owned startup task; its background preloads remain asynchronous. Source reset cancels startup work,
while presentation reset cancels effects and prepared-slot image work without cancelling the startup
caller that may be replacing the pool. Surface activation retains the 250 ms delay. Surface activation
and first preload clear their handles only when the finishing operation's ID still matches the owned
operation, so an older completion cannot remove a newer task's cancellation or joining handle.
Debug tests can replace the surface-activation sleep and receive an outer task completion observer
through `surfaceActivationSleepForTesting`. Release builds exclude the hook; the default surface
delay and download receipt semantics remain unchanged.
The download receipt must be read in the same main-actor step that dispatched the download, without an
intervening suspension, before a later renderer callback can replace it. Prepared/lookahead computation
belongs to `PlaybackCandidateProgression`; proposal installation precedes image preloads and planning
completion. The executor is
included on both platforms through the synchronized `Shared/` folder.

### Frozen planning event/effect interface

This planning interface is frozen: it is the boundary between presentation policy and its collaborators.
The reducer owns demand and validates its lifetime. The facade coordinates session-owner navigation;
the effect executor runs image work and barriers, and planning computes and delivers proposals:

- `ScenePresentationEffect.plan(ScenePresentationPlanningRequest)` carries an immutable `tag: UInt64`,
  `target: ScenePresentationEffectRequest` (the full presentation identity and source), and
  `purpose: ScenePresentationPlanningPurpose`. The reducer increments its sequence before each new
  command (first tag: 1); retries reuse that tag. Identical event sequences produce identical effects.
  A command emitted during user pause is skipped by the facade's command adapter and does not replace the reducer's
  outstanding demand; both reducer and facade retain the previously executed demand, if any.
  Reset replaces reducer state and the navigation generation, so a restarted sequence cannot accept
  a completion from the old session. The tag is neither a navigation token nor a proposal fingerprint.
- `ScenePresentationEvent.effectResult(.planningCompleted(request))` carries the facade's last executed
  automatic demand at proposal delivery time. The reducer may reissue `.plan(request)` unchanged.
  Admission requires an exact outstanding-request match, its target still being current or pending,
  and either a stable current presentation or a failed pending target. User pause rejects completion;
  background suspension alone does not, matching the facade's existing `isAutoPlay` admission gate.
  `.resume` from user pause may reissue the outstanding `.plan(request)` unchanged under the same
  admission rule, after any restored wake-up.
  This relies on an invariant: the facade's `isAutoPlay` gate and the reducer's `.userPaused`
  suspension change together (`updateAutoPlayEnabled`, and readback sync after a reset). A caller that
  turns autoplay off without suspending the reducer breaks demand matching.
  Purpose records why demand was issued, rather than imposing a stricter completion policy: a stable
  photo's demand can still complete after an intervening manual target fails or is cancelled back to
  that photo. Replacing a pending target retires matching demand through an explicit
  `retirePlanningDemand(for:)` call outside attempt bookkeeping (manual restoration cannot hold matching
  demand, so it has no such call); registering
  a different pending target does not retire demand retained by the current photo. Stale completion
  returns no effects and does not append diagnostics. An executed automatic navigation retains the
  photo's old demand. A stale manual-hold restore that makes that photo current again (an inconsistent
  state) could later accept it or, on Play, reissue it; this known edge case is not a restoration or
  admission guarantee.
- `ScenePresentationEffect.restartPreparation(ScenePresentationEffectRequest)` is a separate barrier
  command for an existing target. It allocates no planning tag, creates no navigation demand and has
  no planning completion. It may run while paused.
- Other effect and event payloads are unchanged, including renderer-ready/failed identities, retry
  attempt numbers, manual direction, load-more generations and generation/deadline wake-up pairs.

| Planning purpose | Reducer decision | Executor command |
|---|---|---|
| `nextAutomaticTarget` | The stable deadline needs a new automatic target. | Ask the facade to request the next scene, using redo, the prepared ring, or the existing single-photo path. A SmartFill miss refreshes preparation without synchronous fallback planning. |
| `replaceExhaustedTarget` | The automatic target exhausted retries. | Ask the facade for a new automatic target through the same navigation path. |

Purposes are commands, not hints for the executor to reinterpret from presentation phases or readiness.
Startup and ordinary pending targets already have their barrier, so `restartPreparation` is
idempotent; a restored grace target rebuilds the cancelled barrier before its download command runs.
The facade retains the existing autoplay admission guard and executes the effect array synchronously
in order. Prepared completion dispatch does not add a publication beyond the existing navigation
publications. No new task, actor hop or deferred dispatch is introduced by this protocol.

Prepared proposal delivery is independent of demand. Every fresh install, including lookahead begun
before demand existed, reads the facade's last executed automatic demand at delivery time. Freshness
is checked before installing the session-stamped ring, then prepared and lookahead image preloads run in their existing
order, and only then is a tagged completion sent. This lets the first eligible proposal satisfy waiting
demand without waiting for another refresh to install and stamp the same next scene. A rejected or
paused demand leaves the fresh proposal installed. Speculative delivery with no transported demand only
prepares the ring. If `pendingTransition != nil`, the facade drops the completion before it reaches the
reducer, retaining the installed proposal and the existing transition admission order.
Lookahead stays unstamped in planning storage until its source cursor matches the current prepared
cursor and freshness checks pass; the engine stamps/installs it and alone consumes it on navigation.
Planning code neither inspects presentation policy nor initiates navigation.

### Candidate progression and prepared planning

`PlaybackCandidateProgression` owns preparation alongside the cursor, exclusions and surface/protection
context that already determine its input. The facade supplies a `PreparationInput` value containing the
ordered pool, source name/generation, planning eligibility and candidate-window size. Request capture,
pool fingerprints, both freshness predicates, result-to-scene conversion and lookahead cursor/request
construction stay within that collaborator. The pure `SmartFillPreparedPlanBuilder` remains detached
and `nonisolated`; its request seed, ordinal and raw candidate order are unchanged.

The collaborator delivers immutable `PreparedCompletion` values. The facade supplies current input to
`prepareDelivery`, then installs the returned proposal through the engine, preloads its slots, starts
lookahead computation and forwards the last executed demand, synchronously in that order. A lookahead
completion is stored only after its broader freshness check, may preload images immediately, and is
removed from planning storage when its cursor becomes eligible for transfer; normal freshness is
checked again before installation. The engine retains all session stamping, target indices, ring
consumption and navigation-token invalidation. Preparation never stores a start-time navigation tag.

Refresh cancellation clears only the owned refresh task/generation; identity-checked cleanup cannot
clear a newer refresh started during completion. Lookahead tasks have private per-task handles and
remove only their own handle on completion. A refresh does not cancel speculative lookahead that may
still become eligible. Presentation reset clears the cached proposal at its existing point; in-flight
lookahead still goes through the existing freshness checks on delivery. Releasing the collaborator
cancels its remaining lookahead computations. The effect executor owns prepared/lookahead image-preload
tasks; the facade supplies their unchanged eligibility, asset order and fullsize/high-priority loader. The
diagnostic readback exposes only cached cursor/count values, not proposal or task storage.

`ScenePresentationState.outstandingPlanningRequest` is private reducer state. The facade's
`pendingAutomaticScenePlanningRequest` transports the last executed automatic demand at delivery,
independently of proposal computation lifetime. User-paused commands do not replace this copy or the
reducer's outstanding request: if an automatic grace target exhausts retries while paused, a proposal
arriving after Play can still satisfy the original photo's demand before grace expires. When
`.resume(.userPaused)` resumes automatic presentation, the reducer restores any suspended wake-up first,
then re-emits the unchanged outstanding demand if the same completion-admission rule still applies:
its photo is current or pending, and presentation is stable or the pending target has failed.
Reusing the request preserves the facade's last executed demand. Restoring the wake-up before planning lets navigation replace that wake-up in its
existing order. If Play arrives before an in-flight prepared refresh delivers, the reissued demand restarts
that refresh, so the advance waits for one more planner run. Background resume does not reissue planning
demand, including when Play arrives while the app is still in the background. After grace expires, the original
photo is no longer current or pending, so neither resume nor completion can retry that demand.
Matching cancellation and `resetScenePresentationRuntime()` clear
it; transition acceptance does not. Engine reset/invalidation (including display-mode rebuild) resets
reducer demand but can leave the facade field stale; the reducer rejects that old request. A completion
dropped while user-paused leaves its proposal installed; resume can consume it through the reissued demand
without manufacturing a deadline or catching up paused time. User pause still freezes the frame and rejects
automatic navigation until Play. Candidate progression still advances at transition acceptance; reducer and
retained history still advance at the renderer visible tick. `ScenePresentationEffectExecutor` owns image-task storage
and the barrier; the facade delegates engine access and retained-history coordination to `PlaybackSessionOwner`.

### Session ownership and commit boundaries

`PlaybackSessionOwner` owns the existing engine value, retained history ledger and pending history
commit dictionary privately. Views reach navigation through the facade and receive scene/render
values; no engine, ledger or pending-commit storage is exposed. The owner returns accepted navigation
results, cancellation effects and read-only projections. Planning, downloading, scheduling and
runtime evidence remain with their existing collaborators; the owner introduces no tasks or queues.
The engine and reducer retain their existing interfaces and policy.

Successful transition acceptance still precedes rendering: the facade records publication timing,
applies the captured candidate reservation, prepares lookahead, starts the barrier and executes effects
in the same synchronous order. Renderer readiness does not commit navigation history. On a visible
tick, the owner's synchronous updates execute effects and their publication first, then record the
visibility milestone and first-image timestamps, before applying the retained-ledger commit. Duplicate
or stale callbacks keep the existing reducer admission and publication behavior. A successful history
commit clears all pending commits; cancellation discards only the cancelled transaction.

Previous and redo use retained scene recipes even after the engine trims its render window. Previous
can cancel an accepted but unseen manual target without rolling back candidate progression. Full pool
replacement resets the engine, retained history and pending commits together; initial SmartFill
activation still resets only the engine. Display-mode replacement updates the engine scene and current
ledger entry before invalidation. These distinct reset paths preserve existing behavior, including
their session-identity changes. Pool acquisition and application read current identity values through
the owner each time, so a reset without a source-generation change still rejects stale initial work.

The ledger value types are co-located with the owner in the synchronized Shared folder and compile
on both iOS and tvOS. Its diagnostic history snapshot and fixture hooks are Debug-only.

## 4. Concurrency and state rules

- **Default isolation is `MainActor`.** The app target sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so types are main-actor unless marked otherwise. View models, stores and `AssetsDownloadManager` run on the main actor. Pure logic that must run elsewhere is marked `nonisolated` and `Sendable` (the SmartFill planner and its types, protection snapshots, motion types, lifecycle contracts).
- **Planning runs detached.** `PlaybackCandidateProgression` captures an immutable `SmartFillPreparedPlanRequest` on the main actor, then runs `SmartFillPreparedPlanBuilder.makeResult` in `Task.detached(priority: .utility)` for both refresh and lookahead. The collaborator owns these computation tasks. Delivery checks request/result identity, the ordered pool, source generation, surface, layout policy, protection and display-mode eligibility; ring transfer also checks the current candidate cursor. Stale results never install a proposal or satisfy navigation demand.
- **Generation guards.** Every async result carries the identity it was started for, and stale results are ignored instead of written back:
  - switching the playback source increments the loader's generation exactly once; the facade exposes `playbackSourceGeneration` as a read-only projection for the unchanged SmartFill seed and freshness checks, while the loader validates initial and refill identities before applying results
  - scene presentation targets carry a `ScenePresentationIdentity` (generation + scene id); effect tasks are stored per generation in the executor's private `effectTasks`
  - the reducer rejects stale wake-ups and `loadMore` requests
- **Load-more loading ownership.** `PlaybackPoolLoader` records a separate request ID whenever a random or filtered refill sets `isLoadingMore`. Only that request or a source reset clears the flag: the facade's operation-scoped defer asks the loader to finish on every exit (success, failure, stale result, cancellation), and a source reset clears both the flag and the owner ID. Success and current failures also retain their existing earlier loading publication. This cleanup ID does not participate in result validation: existing source-generation and session checks still decide which assets can be appended, and scene advances within the session remain valid.
- **Cancellation.**
  - Starting a new effect for a generation cancels the old task for it, and `.cancel` effects cancel explicitly.
  - Detached planning is wrapped in `withTaskCancellationHandler`, so cancelling the owning task also cancels the planner task. The builder checks `Task.isCancelled` between steps.
  - `Task.cancel` does not stop an SDWebImage request, so `AssetsDownloadManager` also keeps and cancels the `SDWebImageOperation`.
  - In `PlaybackPoolResolver`, cancellation errors are rethrown, never turned into an empty pool.
- **Settings ignore download activity.** `SettingsView` holds `AssetsDownloadManager.shared` as a plain reference instead of observing it. Observing it re-rendered every settings page on each download event while the slideshow kept loading behind Settings. In UI tests on the iOS 27 simulator, a `UISegmentedControl` switches its selection on touch-up but sends `.valueChanged` only after the next Core Animation commit, through the accessibility layer that UI automation loads; a SwiftUI update in between writes the old binding value back, so the tap reads as the old segment and is lost. Whether taps are also lost without automation or assistive technologies is not verified. On iOS the cache figures refresh from `activeTaskCountChanges` only while the cache page is on screen; on tvOS they refresh for as long as Settings is open, because the settings root entry reads the cache size.
- **One owner for on-screen state.** Only the reducer decides phases, fades and history. The view model executes effects and feeds results back as events. Views do not keep their own lifecycle timers.
- **Paused time does not count.** `SceneActiveTimeClock` excludes paused and background time. The reducer tracks pause and background as separate suspension reasons (`userPaused`, `background`), so resuming from one does not undo the other.
- **Actors.** `SoloVisionPoolFilter` is an `actor` with a bounded LRU cache of Vision results. It is cleared when the server changes.
- **Debug and diagnostics.** The playback sequence recorder, request lifecycle diagnostics and `UI_TEST_*` launch switches are debug-only. Production decisions must not depend on them. `scripts/check_release_guards.py` enforces this and keeps image cache and diagnostics code out of `PlaybackSessionEngine.swift`, `PlaybackSmartFillPlanner.swift` and their adjacent `<Primary>+*.swift` split files.
  `PlatformCompat` owns XCTest detection, long-person-name injection, screenshot connection prefill and the sequence recording switch. XCTest detection returns false in Release. Replay parsing, runtime evidence validation and playback readback injection are compiled only in Debug; their serialized keys stay unchanged.
  The EXIF sampling overlay, snapshots, benchmark entry points and playback debug panel declarations and callers are compiled only in Debug. `PlatformCompat` owns the `UI_TEST_SHOW_EXIF_SAMPLING_DEBUG` switch; normal EXIF tone analysis stays available in both configurations.

## 5. Glossary

Use these words, and the code names in backticks, instead of inventing new ones.

- **asset**: one Immich item (`Asset`) as returned by the API, with EXIF and people.
- **playback source**: what is being played, `PlaybackSource.random` or `.filtered(FilterSelection)`. The persisted default is `DefaultPlaybackMode`; the onboarding choice is `SlideMode`.
- **filter selection**: `FilterSelection`, the chosen album ids and `PersonFilter`s. It also has tag, rating and favorite fields that count toward `isEmpty`, but the pool resolver only uses albums and people.
- **rule**: one album or one person in a filter selection. The pool is the union across rules, with a per-rule request budget.
- **playback pool**: the ordered list of candidate `Asset`s privately owned by `PlaybackPoolLoader` and published through `SlideShowViewModel.assets`, filled by `ImmichAPIService.getRandomAsset` (random) or `PlaybackPoolResolver` (filtered).
- **load more**: appending more assets to the pool when the remaining candidates run low (`loadMoreAssets`, reducer event `.loadMoreNeeded`).
- **cooling pool**: the resolver's recently played list, used to avoid repeats across resolves.
- **candidate cursor**: the index in the pool where planning of the next scene starts.
- **solo-only person filter**: `PersonMatchMode.soloOnly`. A photo passes only if Immich lists one person and Vision finds exactly one face. `.normal` means the person appears. Album rules have no solo constraint.
- **display mode**: `PlaybackDisplayMode`, either `.smartFill` (default) or `.singlePhoto`. It is separate from the playback source.
- **single photo mode**: `PlaybackDisplayMode.singlePhoto`. Every scene has one slot, rendered by `SlideItemView`.
- **SmartFill**: the planner-driven display mode that fills the screen with a single, double or triple layout (`PlaybackSmartFillSceneType`), protecting faces and screen regions. If no layout is acceptable it returns `.fallback` with a `PlaybackSmartFillFallbackReason`.
- **scene**: one screen of playback (`PlaybackScene`), holding one or more slots. Scenes are what fade in and out, and what history records.
- **slot**: one photo position inside a scene (`PhotoSlot`; planner output `PlaybackSmartFillSlot` with role primary/secondary/tertiary and a crop rect in source coordinates).
- **surface**: the drawable playback area the planner lays out for (`PlaybackSmartFillSurface`).
- **readback**: `PlaybackSmartFillSceneReadback`, the planner decision stored on a scene (scene type, fallback category, QA summary). A scene with no readback uses the legacy single photo renderer.
- **protection snapshot**: `PlaybackProtectionSnapshot`, regions of the screen that must not cover important content, such as the system safe area, the top obstruction, the EXIF panel and the control bar, each with a `PlaybackProtectionPriority`. Planner input; a change invalidates prepared scenes.
- **face protection**: keeping detected faces (`FaceBox`, normalized via `FaceBoxGeometry`) fully inside a slot's crop. Immich 2 sends the boxes with each photo; for later versions `AssetFaceBoxService` looks them up. A SmartFill slot whose photo names people without boxes (`Asset.isMissingFaceBoxes`: no `face.read` permission, no answer yet, a person without a matching box, or a photo edited in Immich, whose boxes describe the edited picture) keeps its planned crop and holds still instead of zooming.
- **prepared plan / prepared scene ring**: a SmartFill scene planned ahead of time off the main actor (`SmartFillPreparedPlanRequest` → `SmartFillPreparedPlanResult`), stored as previous/current/next in `PlaybackPreparedSceneRing` and invalidated by `PlaybackPreparedSceneFingerprint` changes.
- **lookahead**: planning one more scene beyond the prepared next scene so its images can load early.
- **prewarm**: in test names, loading the full-size images of prepared or lookahead slots before they are shown (`preloadSmartFillMotionPreparedSlotsIfNeeded`, `preloadSmartFillCandidateWindowIfNeeded`). This is a download, not a decode; the old decode prewarm path was removed and `check_release_guards.py` blocks its symbols.
- **preload window**: the assets around the current index kept loaded (`preloadCount`, `AssetsDownloadManager.preloadPhotos`).
- **playback session**: one run of `PlaybackSessionEngine` (`playbackSessionId`). It is invalidated when the source, filter, solo-only rule or server changes, or the pool is reloaded (`PlaybackSessionInvalidationReason`).
- **transition / navigation token**: a requested scene change (`PlaybackSessionTransition`) and the UUID that identifies it, used to discard late image results.
- **presentation**: the reducer's view of what is on screen (`ScenePresentationState`). Its phases (`ScenePresentationPhase`) are `empty`, `stablePhoto`, `grace`, `transition`, `loading`, `incomingFromLoading`, `paused` and `sourceError`. Layers have roles `stable`, `outgoing` and `incoming`.
- **fade**: the outgoing fade, incoming delay and incoming fade of a transition (`ScenePresentationPacingPolicy`, `SceneLifecycleContract`). Manual navigation uses a shorter pacing than automatic playback.
- **grace**: the current scene stays up while the next target is not ready. After an automatic deadline it lasts a limited time, then a loading transition is shown. After a manual Next or Previous it lasts until the target is ready (then the short manual crossfade) or cancelled; there is no loading gap. A settled photo keeps playing during it. When the press lands mid-transition, the photo the transition was heading to comes back to full opacity with the short manual fade if the user has already seen it, otherwise the photo that was fading out does; anything else still visible fades out behind it. A target that is ready before that photo is fully up cross fades only once it is (while playing).
- **interval**: the user's seconds per scene (`PlaybackSettings.intervalSeconds`). It is raised to a minimum (`PlaybackIntervalPolicy`) and frozen per scene (`SceneLifecycleContract.frozenInterval`).
- **target / readiness**: the scene the reducer is moving to (`ScenePresentationTarget`) and whether its images are `pending`, `ready` or `failed`.
- **prerender barrier**: the wait for every renderer of a hidden incoming scene to decode (`ScenePresentationPrerenderBarrier`, `SceneRendererIdentity`).
- **visible tick**: the display frame after a render transaction completes, reported by `SceneVisibleFrameReporter`. Only this counts as "seen".
- **history (reducer)**: the identities the reducer has seen become visible, in `ScenePresentationState.history`.
- **retained history**: `PlaybackHistoryLedger`, privately coordinated by `PlaybackSessionOwner`, an in-memory list of seen scenes (capped by `PlaybackHistoryLedgerLimits.retainedEntryLimit`) with a cursor. Previous and redo move the cursor; next at the tail appends. It stores scene recipes, not images.
- **manual pending restore**: when the user presses Previous before a manually requested scene became visible, the reducer drops that target and continues the presentation it was holding (`cancelUnseenManualPendingPresentation`): the photo on screen carries on from where it is. A raised photo that the interrupted transition was heading to settles; a photo that was fading out stays up while the transition target decodes again, then the transition runs from it; when that target is automatic, as it usually is, a slow or failed decode falls back to the loading transition after its grace period, as for any automatic target, while a manual one is waited for.
- **suspension**: pausing the reducer for `userPaused` or `background`. Paused time is excluded by `SceneActiveTimeClock`. A user pause in the gap between an automatic fade-out and the delayed fade-in, when nothing is visible, fades the next photo in with the manual pacing and holds it still instead of freezing an empty frame; backgrounding still freezes it. Otherwise a pause freezes the frame where it is, except that a photo being raised for a manual hold finishes its short fade; going to the background ends that fade at once.
- **motion**: slow zoom and pan inside a scene. Allowed per scene by `MotionEligibilityPolicy`, shaped by `SceneAnimationProfile` and `SinglePhotoAnimationTunables`, and solved by `MotionTransformResolver` from a `MotionRuntimeContext`. Rendered motion stops at the end of the scene's longest visible window (`SlideShowViewModel.renderedMotionActiveTime`), which only matters while a photo is held for a manual target that is still loading.
- **Reduce Motion handling**: the system setting is forwarded to the view model (`updateSmartFillMotionReduceMotionEnabled`) and the reducer (`.reduceMotionChanged`). Scenes not yet seen start without motion. A scene already moving freezes on its last sample instead of jumping back, and stays frozen when the setting is turned off.
- **EXIF overlay**: the photo info panel (`ExifInfoView`, toggled by `PlaybackSettings.showExif`). Its text tone comes from `ExifForegroundAnalyzer`. It is kept for single and fallback scenes, not for double and triple layouts (`shouldPreserveExistingExifOverlay`).
- **debug overlay**: the playback diagnostics panel (`DebugOverlayView`, `showDebugOverlay`), available only in debug builds with the debug entry enabled (`PlatformCompat.isPlaybackDebugPanelEnabled`).
- **access protection**: optional PIN gate on settings (`AccessProtectionStore`, `AccessProtectionViewModel`, `PinEntrySheetView`). **recovery** is the state where the flag is on but the PIN is missing from the Keychain (`isRecoveryNeeded`).
- **onboarding session**: the first-boot → mode selection → filter summary sequence (`AppFlowStateMachine.isOnboardingSession`). Only it allows going back to mode selection.
- **live test**: a test that needs a real Immich server configured in `env.xcconfig`; it skips without one.
- **smoke flow**: a core user/system boundary run against public loopback fixtures by `scripts/run_strict_e2e.py --suite smoke-flow`; the manifest maps 19 methods to 21 device flows.
- **evidence**: manually selected screenshot or measurement tooling. Evidence plans retain App Store screenshot classes and the unit target's conditional evidence cases; outputs need human review.

## 6. Testing and tooling

- Test rules, naming, test plans and the `Evidence` split: [docs/TESTING.md](TESTING.md).
- Contributor setup and checks: [CONTRIBUTING.md](../CONTRIBUTING.md#setup).
- Smoke mechanics and scheduling: [Smoke runner](CI_STRICT_RUNNER.md) and [Smoke nightly](CI_NIGHTLY.md).
- Scripts:
  - `run_offline_unit_tests.py`: offline unit tests per platform
  - `run_strict_e2e.py`: smoke flows only
  - `check_test_conventions.py`: test naming and structure lint
  - `check_release_guards.py`: debug-only code, test hooks and layer boundaries
  - `validate_localization_catalog.py`, `scan_chinese_strings.py`: localization
  - `install_git_privacy_hooks.sh`, `git_privacy_gate.py`: privacy gate

  All of these are in `scripts/`.
- Good starting tests for the playback core:
  - `ScenePresentationReducerTests`
  - `PlaybackSessionEngineTests`
  - `PlaybackSmartFillPlannerTests`
  - `PlaybackPoolResolverTests`
  - `SlideShowViewModelNavigationSemanticsTests`
  - `SlideShowViewModelStartupTests`
