import Foundation

/// Asks Immich 3 and later for the face boxes that older servers send with each photo.
struct AssetFaceBoxService {
    typealias FetchFaces = (_ assetID: String) async throws -> [AssetFace]

    struct Lookup {
        fileprivate(set) var facesByAssetID: [String: [AssetFace]] = [:]
        fileprivate(set) var askedAssetIDs: Set<String> = []
        // The server refuses or keeps failing, so asking about more photos now is pointless.
        fileprivate(set) var isServerUnavailable = false

        func applying(to assets: [Asset]) -> [Asset] {
            assets.map { asset in
                guard let faces = facesByAssetID[asset.id] else { return asset }
                return asset.addingFaceBoxes(faces)
            }
        }
    }

    private enum Event {
        case answered(assetID: String, Result<[AssetFace], any Error>)
        case timeEnded
    }

    // Leaves connections free for photo downloads and stays gentle on a home server.
    private static let maximumConcurrentRequestCount: Int = 4
    private static let maximumFailureCount: Int = 4

    // How long the first scenes of a playback source may wait for their boxes.
    let initialWait: Duration
    private let fetchFaces: FetchFaces

    init(
        initialWait: Duration = .seconds(1),
        fetchFaces: @escaping FetchFaces = { try await ImmichAPIService.shared.getFaces(assetID: $0) }
    ) {
        self.initialWait = initialWait
        self.fetchFaces = fetchFaces
    }

    static func needsLookup(_ asset: Asset) -> Bool {
        // The server reports boxes for the edited picture, but the app shows the original one.
        asset.isMissingFaceBoxes && asset.isEdited != true
    }

    /// Asks in the given order until every photo is answered, the time ends, the server refuses or the caller is
    /// cancelled. A photo without an answer keeps missing its boxes.
    func lookUp(_ assets: [Asset], within timeLimit: Duration) async -> Lookup {
        var lookup = Lookup()
        var remainingAssetIDs = assets.filter(Self.needsLookup).map(\.id)[...]
        guard !remainingAssetIDs.isEmpty else { return lookup }

        await withTaskGroup(of: Event.self) { group in
            group.addTask {
                try? await Task.sleep(for: timeLimit)
                return .timeEnded
            }
            var pendingCount = 0
            for _ in 0..<Self.maximumConcurrentRequestCount where askNext(from: &remainingAssetIDs, in: &group) {
                pendingCount += 1
            }

            var failureCount = 0
            while pendingCount > 0, let event = await group.next() {
                guard !Task.isCancelled, case .answered(let assetID, let result) = event else { break }
                pendingCount -= 1
                lookup.askedAssetIDs.insert(assetID)
                switch result {
                case .success(let faces):
                    lookup.facesByAssetID[assetID] = faces
                case .failure(let error):
                    failureCount += 1
                    lookup.isServerUnavailable =
                        Self.isRefusal(error) || failureCount >= Self.maximumFailureCount
                }
                guard !lookup.isServerUnavailable else { break }
                if askNext(from: &remainingAssetIDs, in: &group) {
                    pendingCount += 1
                }
            }
            group.cancelAll()
        }
        return lookup
    }

    private func askNext(from assetIDs: inout ArraySlice<String>, in group: inout TaskGroup<Event>) -> Bool {
        guard let assetID = assetIDs.popFirst() else { return false }
        return group.addTaskUnlessCancelled {
            do {
                return .answered(assetID: assetID, .success(try await fetchFaces(assetID)))
            } catch {
                return .answered(assetID: assetID, .failure(error))
            }
        }
    }

    // Other errors can concern a single photo, for example one that has just been deleted.
    private static func isRefusal(_ error: any Error) -> Bool {
        switch error as? ImmichError {
        case .serverNotConfigured, .invalidAPIKey, .insufficientAPIKeyPermissions, .serverEndpointNotFound:
            return true
        default:
            return false
        }
    }
}
