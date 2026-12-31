import CoreGraphics
import Foundation
import Testing
@testable import immichSlides

@MainActor
@Suite(.sharedPlaybackRuntimeIsolation)
struct AssetFaceBoxServiceTests {
    @Test
    func `server faces fill only the people they belong to`() throws {
        let json = Data(
            """
            [{"id":"face-1","imageWidth":100,"imageHeight":200,"boundingBoxX1":10,"boundingBoxX2":30,"boundingBoxY1":20,"boundingBoxY2":60,"person":{"id":"person-a","name":null}},
             {"id":"face-2","imageWidth":100,"imageHeight":200,"boundingBoxX1":50,"boundingBoxX2":70,"boundingBoxY1":20,"boundingBoxY2":60,"person":null}]
            """.utf8)
        let faces = try JSONDecoder().decode([AssetFace].self, from: json)

        let known = makeAsset(id: "known", people: ["person-a"]).addingFaceBoxes(faces)
        #expect(known.people?.first?.faces?.map(\.boundingBoxX1) == [10])
        #expect(!known.isMissingFaceBoxes)

        // Zooming could cut off person-b, whose box could not be told apart.
        let mixed = makeAsset(id: "mixed", people: ["person-a", "person-b"]).addingFaceBoxes(faces)
        #expect(mixed.people?.first?.faces?.count == 1)
        #expect(mixed.isMissingFaceBoxes)

        // The planner ignores a box outside the picture, so it must not count as a known face either.
        let outside = AssetFace(
            box: FaceBox(
                boundingBoxX1: -10, boundingBoxX2: 30, boundingBoxY1: 20, boundingBoxY2: 60, imageWidth: 100,
                imageHeight: 200),
            personID: "person-a")
        #expect(makeAsset(id: "outside", people: ["person-a"]).addingFaceBoxes([outside]).isMissingFaceBoxes)
    }

    @Test
    func `only unedited photos that came without boxes are asked about`() async {
        var askedIDs: [String] = []
        let service = AssetFaceBoxService { assetID in
            askedIDs.append(assetID)
            return [makeFace(personID: "person-a")]
        }
        var edited = makeAsset(id: "edited", people: ["person-a"])
        edited.isEdited = true
        let assets = [
            makeAsset(id: "old-server", people: ["person-a"], faces: []),
            makeAsset(id: "nobody", people: []),
            edited,
            makeAsset(id: "new-server", people: ["person-a"])
        ]

        let filled = await service.lookUp(assets, within: lookupTimeLimit).applying(to: assets)

        #expect(askedIDs == ["new-server"])
        #expect(filled.map(\.isMissingFaceBoxes) == [false, false, true, false])
    }

    @Test
    func `a refusal stops the lookup while a single failing photo does not`() async {
        let assets = (0..<40).map { makeAsset(id: "asset-\($0)", people: ["person-a"]) }

        var refusedCount = 0
        let refused = await AssetFaceBoxService { _ in
            refusedCount += 1
            throw ImmichError.insufficientAPIKeyPermissions
        }.lookUp(assets, within: lookupTimeLimit)
        #expect(refused.isServerUnavailable)
        #expect(refusedCount < assets.count / 2)
        #expect(refused.applying(to: assets).allSatisfy { $0.isMissingFaceBoxes })

        let partial = await AssetFaceBoxService { assetID in
            if assetID == "asset-0" { throw ImmichError.internalServerError(CancellationError()) }
            return [makeFace(personID: "person-a")]
        }.lookUp(assets, within: lookupTimeLimit)
        #expect(!partial.isServerUnavailable)
        #expect(partial.applying(to: assets).filter(\.isMissingFaceBoxes).map(\.id) == ["asset-0"])
    }

    @Test
    func `a silent server cannot hold the lookup past its time`() async {
        let assets = [makeAsset(id: "asset-a", people: ["person-a"])]
        let lookup = await AssetFaceBoxService { _ in
            try await Task.sleep(for: lookupTimeLimit)
            return [makeFace(personID: "person-a")]
        }.lookUp(assets, within: .zero)

        #expect(lookup.applying(to: assets).allSatisfy { $0.isMissingFaceBoxes })
        #expect(!lookup.isServerUnavailable)
    }

    @Test(arguments: [true, false])
    func `a photo of people zooms only when their faces are known`(hasFaceBoxes: Bool) throws {
        let vm = makeViewModel(AssetFaceBoxService { _ in [] })
        vm.replacePlaybackAssetsForTesting([
            makeAsset(id: "asset-a", people: ["person-a"], faces: hasFaceBoxes ? [makeFace(personID: nil).box] : nil)
        ])
        let slot = try #require(vm.safeCurrentScene?.photoSlots.first)
        let context = MotionRuntimeContext(
            sceneId: "scene", renderRole: .settled, lifecycle: SceneLifecycleContract(configuredInterval: 5),
            motionActiveTime: 2, isMotionEnabled: true, isReduceMotionEnabled: false)

        let frame = SmartFillMotionSlotFrameResolver.resolve(
            SmartFillMotionSlotFrameInput(
                motionContext: context, slot: slot,
                renderGeometry: MotionSlotRenderGeometry(
                    slotSize: CGSize(width: 1920, height: 1080),
                    imageFrameInSlot: CGRect(x: 0, y: -100, width: 1920, height: 1280))))
        #expect(frame.transform.isIdentity == !hasFaceBoxes)
    }

    @Test
    func `photos after the first scenes get their boxes while playback runs`() async throws {
        let gate = Gate()
        let vm = makeViewModel(
            AssetFaceBoxService(initialWait: lookupTimeLimit) { assetID in
                if assetID == "asset-29" { await gate.wait() }
                return [makeFace(personID: "person-a")]
            })
        vm.loadAssetsHookForTesting = { _ in (0..<30).map { makeAsset(id: "asset-\($0)", people: ["person-a"]) } }

        try #require(await vm.loadAssets())
        #expect(vm.safeCurrentScene?.photoSlots.allSatisfy { !$0.asset.isMissingFaceBoxes } == true)
        #expect(vm.assets.last?.isMissingFaceBoxes == true)
        let fingerprintBeforeTopUp = vm.makePreparedSmartFillSceneFingerprint()

        gate.open()
        #expect(await waitUntil { !vm.assets.contains { $0.isMissingFaceBoxes } })
        #expect(vm.assets.map(\.id) == (0..<30).map { "asset-\($0)" })
        #expect(vm.makePreparedSmartFillSceneFingerprint() != fingerprintBeforeTopUp)
    }

    @Test(arguments: [false, true])
    func `leaving a playback source or SmartFill stops asking about its photos`(switchesDisplayMode: Bool)
        async throws
    {
        let gate = Gate()
        var askedCount = 0
        var finishedCount = 0
        let vm = makeViewModel(
            AssetFaceBoxService(initialWait: lookupTimeLimit) { _ in
                askedCount += 1
                if askedCount > 24 { await gate.wait() }
                finishedCount += 1
                return [makeFace(personID: "person-a")]
            })
        vm.loadAssetsHookForTesting = { _ in (0..<60).map { makeAsset(id: "asset-\($0)", people: ["person-a"]) } }
        try #require(await vm.loadAssets())
        let runningCount = 4
        try #require(await waitUntil { askedCount == 24 + runningCount })

        if switchesDisplayMode {
            vm.applyPlaybackSettings(PlaybackSettings(displayMode: .singlePhoto))
        } else {
            vm.preparePlaybackSourceForPresentation(to: .filtered(FilterSelection(albumIds: ["album-a"])))
        }
        gate.open()
        #expect(await waitUntil { finishedCount == 24 + runningCount })
        if switchesDisplayMode {
            try #require(await vm.loadAssets())
        }
        for _ in 0..<200 { await Task.yield() }

        #expect(askedCount == 24 + runningCount)
    }

    @Test
    func `a photo that stays without boxes does not keep refilling an exhausted solo pool`() async throws {
        var refillCount = 0
        let vm = makeViewModel(
            AssetFaceBoxService(initialWait: lookupTimeLimit) { _ in [] },
            source: .filtered(
                FilterSelection(personFilters: [PersonFilter(personId: "person-a", matchMode: .soloOnly)])))
        vm.loadAssetsHookForTesting = { _ in (0..<3).map { makeAsset(id: "asset-\($0)", people: ["person-a"]) } }
        vm.loadMoreAssetsHookForTesting = { _ in
            refillCount += 1
            return []
        }
        try #require(await vm.loadAssets())

        vm.markCurrentSmartFillPoolConsumedForTesting()
        vm.refreshPreparedSmartFillSceneRingIfPossible()
        try #require(await waitUntil { refillCount > 0 && !vm.isLoadingMore })
        for _ in 0..<2_000 { await Task.yield() }

        #expect(refillCount == 1)
    }

    private let lookupTimeLimit: Duration = .seconds(TestWait.seconds(.infrastructure(60)))

    private func makeViewModel(_ service: AssetFaceBoxService, source: PlaybackSource = .random) -> SlideShowViewModel {
        let vm = SlideShowViewModel(source: source, faceBoxService: service)
        vm.smartFillMotionPreparedSlotPreloadHookForTesting = { _ in }
        vm.initialPhotoLoadHookForTesting = { _ in }
        vm.updateSmartFillSurfaceForTesting(
            PlaybackSmartFillSurface(
                pixelSize: PlaybackPlanningPixelSize(width: 1920, height: 1080), profile: .appleTV,
                orientation: .landscape))
        return vm
    }

    private func makeAsset(id: String, people: [String], faces: [FaceBox]? = nil) -> Asset {
        Asset(
            id: id, type: "IMAGE", isFavorite: false, isTrashed: false, isArchived: false, exifInfo: nil,
            people: people.map { People(id: $0, name: "", isHidden: false, isFavorite: false, faces: faces) },
            tags: nil, livePhotoVideoID: nil, width: 4000, height: 2400)
    }

    private func makeFace(personID: String?) -> AssetFace {
        AssetFace(
            box: FaceBox(
                boundingBoxX1: 1600, boundingBoxX2: 2000, boundingBoxY1: 800, boundingBoxY2: 1200, imageWidth: 4000,
                imageHeight: 2400),
            personID: personID)
    }
}

// Waiting ends when the gate opens or the waiting task is cancelled, like a network request.
@MainActor
private final class Gate {
    private var openings: [AsyncStream<Never>.Continuation] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        let (stream, opening) = AsyncStream<Never>.makeStream()
        openings.append(opening)
        for await _ in stream {}
    }

    func open() {
        isOpen = true
        openings.forEach { $0.finish() }
    }
}
