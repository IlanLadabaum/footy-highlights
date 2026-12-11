import FootyKit
import Foundation

// Live-data check for the data layer. Prints counts only, never original titles or scores.
// Usage: swift run footy-cli [path/to/.env] [--only ID[,ID…]]
//   --only: refresh just those leagues (as a league's own button does), then show which leagues count as updated.

@MainActor
func run() async {
    let (envArgument, only) = parseArguments(Array(CommandLine.arguments.dropFirst()))
    let envPath = envArgument ?? findEnv()
    guard let envPath else {
        print("No .env found. Pass its path as the first argument.")
        exit(1)
    }
    let keys = EnvFile.keys(from: URL(fileURLWithPath: envPath))
    print(
        "Keys: YouTube \(presence(keys.youTube)), football-data \(presence(keys.footballData)), "
            + "Bzzoiro \(presence(keys.bzzoiro))"
    )

    let config = AppConfig.bundled()
    let store: Store
    do {
        store = try Store(inMemory: true)
    } catch {
        print("Store error: \(error)")
        exit(1)
    }
    let started = Date()
    let refresher = Refresher(config: config, store: store)
    let report = await refresher.refresh(keys: keys, only: only, force: true)
    print(
        String(
            format:
                "Refresh: %.0fs, %d highlight videos, %d competitions' fixtures, ~%d YouTube units, "
                + "%d football-data requests, %d Bzzoiro requests",
            Date().timeIntervalSince(started), report.newVideos, report.fixtureCompetitionsUpdated,
            report.youTubeUnits, report.footballDataRequests, report.bzzoiroRequests))
    for error in report.errors { print("  ! \(error)") }
    if let only {
        await reportLeagueRefresh(only: only, refresher: refresher, store: store, config: config, keys: keys)
        return
    }

    let library = LibraryBuilder(config: config).build(
        fixtures: store.fixtures(), videos: store.videos(), flags: store.flags())
    print("")
    print("Competition         data      rounds  matches  playable  matched  unmatched  no-hl  pending  durations")
    for competition in library.competitions {
        let entries = competition.rounds.flatMap(\.matches)
        let playable = entries.filter(\.isPlayable)
        let matched = playable.filter { $0.fixture != nil }.count
        let unmatched = playable.filter { $0.fixture == nil }.count
        let noHighlights = entries.filter { $0.availability == .noHighlights }.count
        let pending = entries.filter { $0.availability == .highlightsPending }.count
        let withDuration = playable.filter { $0.video?.durationSeconds != nil }.count
        print(
            competition.config.name.padding(toLength: 20, withPad: " ", startingAt: 0)
                + (competition.usesFixtureData ? "fixtures " : "titles   ")
                + pad(competition.rounds.count, 7) + pad(entries.count, 9) + pad(playable.count, 10)
                + pad(matched, 9) + pad(unmatched, 11) + pad(noHighlights, 7) + pad(pending, 9) + pad(withDuration, 11))
        if let latest = competition.rounds.first {
            print("    latest round: \(latest.name) (\(latest.matches.count) matches, layout \(latest.layout))")
        }
    }
    // Matches offering the extended / normal toggle.
    let withCuts = library.competitions.flatMap { $0.rounds.flatMap(\.matches) }.filter(\.hasCutChoice)
    print("")
    print(
        "Extended/normal toggle: \(withCuts.count) matches "
            + Dictionary(grouping: withCuts, by: \.competitionId)
            .map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", "))

    // Competitions with more than one in-app source: playable matches for each source order (counts only).
    let channelOf = Dictionary(store.videos().map { ($0.id, $0.channelKey) }, uniquingKeysWith: { first, _ in first })
    for competition in config.competitionsByPriority where !competition.sourceOrderOptions.isEmpty {
        print("\(competition.name) sources:")
        for order in competition.sourceOrderOptions {
            let options = LibraryOptions(sourceOrder: [competition.id: order], hasFixtureData: keys.footballData != nil)
            let built = LibraryBuilder(config: config).build(
                fixtures: store.fixtures(), videos: store.videos(), flags: [:], options: options)
            let entries = built.competition(competition.id)?.rounds.flatMap(\.matches) ?? []
            let played = entries.filter { $0.fixture?.status.isFinal == true }
            let playable = played.filter(\.isPlayable)
            let bySource = Dictionary(grouping: playable) { $0.video.map { channelOf[$0.id] ?? "?" } ?? "?" }
                .map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", ")
            // Several candidate videos from one channel for the same match (picked the longest).
            let multiple = playable.filter { entry in
                let videoChannels = entry.flagKeys.compactMap { key -> String? in
                    if case .video(let id) = key { return channelOf[id] }
                    return nil
                }
                return videoChannels.filter { $0 == channelOf[entry.video!.id] }.count > 1
            }.count
            print(
                "  \(order.joined(separator: " > ")): \(playable.count)/\(played.count) finished matches playable "
                    + "(\(bySource)); \(multiple) with several candidates")
        }
    }

    // Team names only (no titles, no scores): unmatched videos from clean channels and fixtures without highlights.
    if CommandLine.arguments.contains("--debug") {
        for competition in library.competitions {
            for entry in competition.rounds.flatMap(\.matches) {
                if entry.isPlayable, entry.fixture == nil, competition.usesFixtureData, !entry.spoilerProneTitle {
                    print("  unmatched [\(competition.id)] \(entry.homeName) | \(entry.awayName)")
                }
                if entry.availability == .noHighlights, competition.id != "LALIGA" {
                    print("  no highlight [\(competition.id)] \(entry.homeName) v \(entry.awayName)")
                }
            }
        }
    }
    // Spot-check neutral titles (team names + round, no results) for the latest round of each competition.
    if CommandLine.arguments.contains("--titles") {
        for competition in library.competitions {
            for entry in competition.rounds.first?.matches.prefix(3) ?? [] { print("  \(entry.neutralTitle)") }
        }
    }
}

func pad(_ value: Int, _ width: Int) -> String {
    let text = String(value)
    return String(repeating: " ", count: max(0, width - text.count)) + text
}

func findEnv() -> String? {
    var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    for _ in 0..<4 {
        let candidate = dir.appendingPathComponent(".env")
        if FileManager.default.fileExists(atPath: candidate.path) { return candidate.path }
        dir.deleteLastPathComponent()
    }
    return nil
}

func presence(_ key: String?) -> String { key == nil ? "missing" : "present" }

/// `[path/to/.env] [--only ID,ID]` → the .env path (if given) and the leagues to refresh (nil = all).
func parseArguments(_ args: [String]) -> (envPath: String?, only: Set<String>?) {
    let onlyIndex = args.firstIndex(of: "--only")
    let only = onlyIndex.flatMap {
        args.indices.contains($0 + 1) ? Set(args[$0 + 1].split(separator: ",").map(String.init)) : nil
    }
    let positional = args.enumerated().filter { !$0.element.hasPrefix("--") && $0.offset != (onlyIndex ?? -2) + 1 }
    return (positional.first?.element, only)
}

/// `--only`: which leagues the refresh left updated, then how long each pre-loaded league takes on its own.
@MainActor
func reportLeagueRefresh(
    only: Set<String>, refresher: Refresher, store: Store, config: AppConfig, keys: APIKeys
) async {
    let updated = config.competitionsByPriority.filter { refresher.lastUpdated($0.id, keys: keys) != nil }
    print("Updated leagues: \(updated.map(\.id).joined(separator: ", "))")
    // Pre-loaded leagues (same channels) then only need their fixtures.
    let others = Set(config.competitions.map(\.id)).subtracting(only).filter { id in
        refresher.lastUpdated(id, keys: keys) == nil
            && store.videos().contains { video in
                config.competition(id: id)?.sources.contains { $0.channel == video.channelKey } ?? false
            }
    }
    for id in others.sorted() {
        let start = Date()
        let second = await refresher.refresh(keys: keys, only: [id], force: true)
        print(
            String(
                format: "Then %@: %.1fs, ~%d YouTube units, %d football-data, %d Bzzoiro requests", id,
                Date().timeIntervalSince(start), second.youTubeUnits, second.footballDataRequests,
                second.bzzoiroRequests))
    }
}

await run()
