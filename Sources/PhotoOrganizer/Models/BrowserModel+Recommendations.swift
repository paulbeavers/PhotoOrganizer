import Foundation
import PhotoOrganizerCore

/// How far Recommend has got.
struct RecommendProgress: Equatable {
    var done = 0
    var total = 0
}

/// Culling recommendations: Recommend analyzes the photos shown (bursts, soft frames, closed
/// eyes, exposure, image quality; see
/// `Recommender`) and opens the "Recommendations" smart collection. Suggestions only: nothing is
/// flagged or moved. Results are cached on this Mac (`RecommendationStore`).
extension BrowserModel {
    static let collectionName = "Recommendations"
    /// What the collection was called before it also showed the frames to keep.
    static let earlierCollectionName = "Suggested Rejects"

    func recommendation(for url: URL) -> Recommendation? {
        recommendations[RecommendationStore.key(url)]
    }

    func loadRecommendations() {
        let store = recommendationStore
        Task {
            let contents = await Task.detached(priority: .utility) { store.load() }.value
            analysisCache = contents.analyses
            recommendations = contents.recommendations
        }
    }

    /// Suggestions follow photos the app moved (e.g. unflagging moves a reject back to Imported).
    func relocateRecommendations(_ moves: [URL: URL]) {
        var updated = recommendations
        for (old, new) in moves {
            if let recommendation = updated.removeValue(forKey: RecommendationStore.key(old)) {
                updated[RecommendationStore.key(new)] = recommendation
            }
        }
        guard updated != recommendations else { return }
        recommendations = updated
        saveRecommendations()
    }

    private func saveRecommendations() {
        var contents = RecommendationStore.Contents()
        contents.analyses = analysisCache
        contents.recommendations = recommendations
        let store = recommendationStore
        Task.detached(priority: .utility) { try? store.save(contents) }
    }

    /// Analyzes the days of the photos shown and opens Recommendations. Always the whole day
    /// (its Imported, Picked and Rejected folders), wherever it's pressed, so the result doesn't
    /// depend on the view: run from Recommendations itself, it still sees the frames a burst was
    /// compared with. Picked frames are the ones bursts keep; rejected ones are left out (decided);
    /// only unflagged photos (and a burst's picked keeper) get suggestions.
    func recommend() {
        guard recommendProgress == nil, !blockedByDataFolderMove() else { return }
        let folders = Set(visiblePhotos.map { CullFolders.dayFolder(of: $0.url) ?? $0.url.deletingLastPathComponent() })
        guard !folders.isEmpty else { return }
        let cache = analysisCache
        recommendProgress = RecommendProgress()

        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> (members: [URL], analyzed: [Recommender.Shot], picked: Set<String>, unflagged: Set<String>, cache: [String: ShotAnalysis]) in
                // Every photo of those days, with its flag read from the sidecar.
                var files: [URL] = []
                for folder in folders {
                    let isDay = [CullFolders.imported, CullFolders.picked, CullFolders.rejected]
                        .contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
                    files += ((try? FolderScanner.photos(in: folder, recursive: isDay)) ?? []).map(\.url)
                }
                let store = TagStore()
                var flags: [URL: PhotoTags] = [:]
                for url in files { flags[url] = store.tags(for: url) }

                // One shot per stack (a RAW+JPEG pair is one picture): the RAW if there is one.
                var stacks: [String: [URL]] = [:]
                for url in files { stacks[BrowserModel.stackKey(for: url), default: []].append(url) }
                let decided = stacks.filter { $0.value.contains { flags[$0]?.isRejected == true } }.keys
                for key in decided { stacks.removeValue(forKey: key) }
                let picked = Set(stacks.filter { $0.value.contains { flags[$0]?.isPicked == true } }.keys)
                let unflagged = Set(stacks.keys).subtracting(picked)
                let total = stacks.count
                Task { @MainActor in self.recommendProgress?.total = total }

                var analyzed: [Recommender.Shot] = []
                var cache = cache
                for (index, (key, members)) in stacks.sorted(by: { $0.key < $1.key }).enumerated() {
                    let file = members.first(where: Sidecar.isRaw) ?? members.sorted { $0.path < $1.path }[0]
                    let identity = RecommendationStore.identity(of: file)
                    let analysis = identity.flatMap { cache[$0] }.flatMap { $0.isCurrent ? $0 : nil }
                        ?? Recommender.analyze(file)
                    if let analysis {
                        if let identity { cache[identity] = analysis }
                        analyzed.append((key, file.lastPathComponent, analysis))
                    }
                    let done = index + 1
                    Task { @MainActor in self.recommendProgress?.done = done }
                }
                return (files, analyzed, picked, unflagged, cache)
            }.value
            let suggestions = Recommender.recommend(outcome.analyzed, kept: outcome.picked)

            // Replace those days' earlier suggestions. Unflagged shots get theirs; a picked shot
            // only when it's the frame a burst keeps.
            var updated = recommendations
            for url in outcome.members {
                updated.removeValue(forKey: RecommendationStore.key(url))
                let key = Self.stackKey(for: url)
                guard let suggestion = suggestions[key],
                      outcome.unflagged.contains(key) || (outcome.picked.contains(key) && suggestion.suggestion == .bestOfBurst)
                else { continue }
                updated[RecommendationStore.key(url)] = suggestion
            }
            analysisCache = outcome.cache
            recommendations = updated
            recommendProgress = nil
            saveRecommendations()
            openRecommendations()
        }
    }

    /// The project's "Recommendations" smart collection (made the first time): the suggested
    /// rejects, and each burst's frame to keep beside them so the burst can be compared. Live: a
    /// photo leaves it once it's rejected.
    private func openRecommendations() {
        let rules = SmartRules(rules: [SmartRule(field: .suggestion, op: .is, value: SmartSuggestion.any.rawValue),
                                       SmartRule(field: .flag, op: .isNot, value: "rejected")])
        let smart = dataFolder.collections.filter { $0.kind == .smart }
        var collection = smart.first { $0.name == Self.collectionName }
            ?? smart.first { $0.name == Self.earlierCollectionName }
            ?? PhotoCollection(name: Self.collectionName, kind: .smart, rules: rules)
        // Made by an earlier version: the new name, and rules that include the frames to keep.
        let earlier = SmartRules(rules: [SmartRule(field: .suggestion, op: .is, value: SmartSuggestion.reject.rawValue),
                                         SmartRule(field: .flag, op: .is, value: "unflagged")])
        if dataFolder.collection(collection.id) == nil || collection.name == Self.earlierCollectionName
            || stripIDs(collection.effectiveRules) == stripIDs(earlier) {
            collection.name = Self.collectionName
            if stripIDs(collection.effectiveRules) == stripIDs(earlier) || collection.rules == nil { collection.rules = rules }
            dataFolder.save(collection)
        }
        open(.collection(collection.id))
    }

    private func stripIDs(_ rules: SmartRules) -> [String] {
        rules.rules.map { "\($0.field.rawValue)|\($0.op.rawValue)|\($0.value)" } + [rules.matchAll ? "all" : "any"]
    }
}
