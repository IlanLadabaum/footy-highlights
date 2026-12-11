import Foundation

public struct RefreshReport: Sendable, Equatable {
    public var skipped = false
    public var newVideos = 0
    public var fixtureCompetitionsUpdated = 0
    public var youTubeUnits = 0
    public var footballDataRequests = 0
    public var bzzoiroRequests = 0
    /// User-facing problems (bad key, quota, network). Shown non-blocking.
    public var errors: [String] = []

    public init() {}

    mutating func merge(_ other: RefreshReport) {
        newVideos += other.newVideos
        fixtureCompetitionsUpdated += other.fixtureCompetitionsUpdated
        youTubeUnits += other.youTubeUnits
        footballDataRequests += other.footballDataRequests
        bzzoiroRequests += other.bzzoiroRequests
        errors += other.errors
    }
}

/// Pulls fresh data into the local store following the plan's rules: launch + manual refresh,
/// at most every 15 minutes; one football-data request per competition (daily, or sooner around
/// match days); YouTube uploads scanned back to the season start, then incrementally.
@MainActor
public final class Refresher {
    public static let minimumInterval: TimeInterval = 15 * 60
    public static let fixtureMaxAge: TimeInterval = 24 * 3600
    /// Current standings are fetched only to spot point deductions (the table itself is built from results).
    /// Deductions are rare, so weekly keeps most refreshes to one football-data request per league.
    public static let deductionCheckInterval: TimeInterval = 7 * 86_400
    /// Stored highlights not returned by a channel scan for this long are looked up by ID, keeping cached
    /// data within YouTube's 30-day rule without re-reading whole channels.
    public static let recheckAge: TimeInterval = 20 * 86_400
    static let incrementalOverlap: TimeInterval = 2 * 86_400

    let config: AppConfig
    let store: Store
    let parser: TitleParser
    let throttle: RequestThrottle
    let http: HTTPClient

    public init(
        config: AppConfig, store: Store, throttle: RequestThrottle = RequestThrottle(),
        http: HTTPClient = URLSessionHTTPClient()
    ) {
        self.config = config
        self.store = store
        self.parser = TitleParser(config: config)
        self.throttle = throttle
        self.http = http
    }

    public var lastRefresh: Date? { store.syncDate("refresh") }

    // MARK: Per-league status

    /// The channels a league's videos come from with the viewer's sources: scanning these updates its videos.
    func channels(for competition: CompetitionConfig, keys: APIKeys, sourceOrder: [String: [String]]) -> [String] {
        let options = LibraryOptions(sourceOrder: sourceOrder, hasFixtureData: keys.value(.footballData) != nil)
        let channels =
            options.channels(for: competition, config: config)
            + competition.sources.filter { $0.effectiveRole == .browserFallback }.map(\.channel)
        return Array(Set(channels)).sorted()
    }

    /// The league's fixtures come from a source whose key is saved.
    func hasFixtureSource(_ competition: CompetitionConfig, keys: APIKeys) -> Bool {
        competition.fixtureKey.map { keys.value($0) != nil } ?? false
    }

    /// When the league was last fully checked: all its channels **and** its fixtures/table (when it has a fixture
    /// source). A scan of a shared channel for another league updates its videos ("pre-loading"), but the league
    /// only counts as updated once its fixtures are checked too. Nil = never.
    public func lastUpdated(_ competitionId: String, keys: APIKeys, sourceOrder: [String: [String]] = [:]) -> Date? {
        guard let competition = config.competition(id: competitionId) else { return nil }
        var dates = channels(for: competition, keys: keys, sourceOrder: sourceOrder)
            .map { store.syncDate(Self.channelCheckedKey($0)) }
        if hasFixtureSource(competition, keys: keys) {
            dates.append(store.syncDate(Self.fixturesCheckedKey(competition.id)))
        }
        guard !dates.isEmpty, !dates.contains(nil) else { return nil }
        return dates.compactMap { $0 }.min()
    }

    /// The leagues `refresh` would fetch: all of `ids` when forced (a league's own button), otherwise those not
    /// updated in the last 15 minutes.
    public func dueLeagues(
        _ ids: Set<String>, keys: APIKeys, sourceOrder: [String: [String]] = [:], force: Bool = false,
        now: Date = Date()
    ) -> Set<String> {
        guard !force else { return ids }
        return ids.filter { id in
            guard let last = lastUpdated(id, keys: keys, sourceOrder: sourceOrder) else { return true }
            return now.timeIntervalSince(last) >= Self.minimumInterval
        }
    }

    static func channelCheckedKey(_ channelKey: String) -> String { "checked:yt:\(channelKey)" }
    static func fixturesCheckedKey(_ competitionId: String) -> String { "checked:fx:\(competitionId)" }

    // MARK: Refresh

    /// `enabled`: competition IDs the user follows. Others aren't fetched at all (nil = all).
    /// `only`: the leagues asked for (a league's own button, launch); nil = every followed league. Their channels
    /// are scanned (which also stores new videos for other leagues on those channels) and only their fixtures are
    /// fetched. Without `force`, leagues updated in the last 15 minutes are left out.
    /// `sourceOrder`: the viewer's in-app sources per competition (see `LibraryOptions`); unused channels aren't scanned.
    public func refresh(
        keys: APIKeys, enabled: Set<String>? = nil, only: Set<String>? = nil, sourceOrder: [String: [String]] = [:],
        force: Bool = false, now: Date = Date()
    ) async -> RefreshReport {
        var report = RefreshReport()
        let requested = Set(
            config.competitionsByPriority.map(\.id)
                .filter { (enabled?.contains($0) ?? true) && (only?.contains($0) ?? true) })
        let due = dueLeagues(requested, keys: keys, sourceOrder: sourceOrder, force: force, now: now)
        let competitions = config.competitionsByPriority.filter { due.contains($0.id) }
        if competitions.isEmpty {
            report.skipped = true
            return report
        }
        let season = Season.year(containing: now)
        // football-data and YouTube are independent, so they're fetched at the same time.
        async let fixturesPart = fixturesReport(
            keys: keys, competitions: competitions, season: season, force: force, now: now)
        async let bzzoiroPart = bzzoiroReport(keys: keys, competitions: competitions, force: force, now: now)
        async let videosPart = videosReport(
            keys: keys, competitions: competitions, sourceOrder: sourceOrder, now: now)
        let (fixtures, bzzoiro, videos) = await (fixturesPart, bzzoiroPart, videosPart)
        report.merge(fixtures)
        report.merge(bzzoiro)
        report.merge(videos)
        store.purgeStaleVideos(now: now)
        if report.errors.isEmpty || report.newVideos > 0 || report.fixtureCompetitionsUpdated > 0 {
            store.setSync("refresh", date: now)
        }
        return report
    }

    private func fixturesReport(
        keys: APIKeys, competitions: [CompetitionConfig], season: Int, force: Bool, now: Date
    ) async -> RefreshReport {
        var report = RefreshReport()
        if let key = keys.footballData, !key.isEmpty {
            await refreshFixtures(
                key: key, competitions: competitions, season: season, force: force, now: now, report: &report)
        }
        return report
    }

    private func videosReport(
        keys: APIKeys, competitions: [CompetitionConfig], sourceOrder: [String: [String]], now: Date
    ) async -> RefreshReport {
        var report = RefreshReport()
        guard let key = keys.youTube, !key.isEmpty else {
            report.errors.append("Add a YouTube API key in Settings to find highlights.")
            return report
        }
        let channelKeys = Set(
            competitions.flatMap { channels(for: $0, keys: keys, sourceOrder: sourceOrder) })
        await refreshVideos(key: key, channelKeys: channelKeys.sorted(), now: now, report: &report)
        return report
    }

    private func bzzoiroReport(
        keys: APIKeys, competitions: [CompetitionConfig], force: Bool, now: Date
    ) async -> RefreshReport {
        var report = RefreshReport()
        if let key = keys.value(.bzzoiro) {
            await refreshBzzoiro(key: key, competitions: competitions, force: force, now: now, report: &report)
        }
        return report
    }

    // MARK: Bzzoiro

    /// Same rules as football-data: one season download per league (1 season lookup + 1–2 pages), daily or
    /// sooner around match days, and the current table weekly for point deductions.
    func refreshBzzoiro(
        key: String, competitions: [CompetitionConfig], force: Bool = false, now: Date, report: inout RefreshReport
    ) async {
        let client = BzzoiroClient(apiKey: key, http: http)
        let existing = Dictionary(grouping: store.fixtures(), by: \.competitionId)
        for competition in competitions {
            guard let leagueId = competition.bzzoiroLeagueId, let code = competition.standingsCode else { continue }
            let syncKey = "bz:\(leagueId)"
            let stored = existing[competition.id] ?? []
            let latestSeason = stored.map(\.season).max()
            let current = stored.filter { $0.season == latestSeason }
            guard Self.fixturesNeedRefresh(last: store.syncDate(syncKey), stored: current, force: force, now: now)
            else {
                store.setSync(Self.fixturesCheckedKey(competition.id), date: now)
                continue
            }
            do {
                guard let season = try await client.currentSeason(leagueId: leagueId) else { continue }
                report.bzzoiroRequests += 1
                let fixtures = try await client.fixtures(
                    leagueId: leagueId, season: season, competitionId: competition.id)
                report.bzzoiroRequests += max(1, (fixtures.count + 199) / 200)
                store.replaceFixtures(fixtures, competitionId: competition.id, season: season.year)
                store.setSync(syncKey, date: now)
                store.setSync(Self.fixturesCheckedKey(competition.id), date: now)
                report.fixtureCompetitionsUpdated += 1
                let fetched = store.standingsFetchedAt(code: code, season: season.year)
                if fetched == nil || now.timeIntervalSince(fetched!) > Self.deductionCheckInterval {
                    if let rows = try? await client.currentStandings(leagueId: leagueId) {
                        store.setStandings(rows, code: code, season: season.year, at: now)
                    }
                    report.bzzoiroRequests += 1
                }
            } catch let error as BzzoiroError {
                report.errors.append(error.localizedDescription)
                if error == .invalidKey || error == .rateLimited { return }
            } catch {
                report.errors.append("Couldn't reach Bzzoiro (\(error.localizedDescription)).")
                return
            }
        }
    }

    // MARK: football-data

    func refreshFixtures(
        key: String, competitions: [CompetitionConfig], season: Int, force: Bool = false, now: Date,
        report: inout RefreshReport
    ) async {
        let client = FootballDataClient(apiKey: key, throttle: throttle, http: http)
        let existing = Dictionary(grouping: store.fixtures(), by: \.competitionId)
        for competition in competitions {
            guard let code = competition.footballDataCode else { continue }
            let syncKey = "fd:\(code):\(season)"
            let last = store.syncDate(syncKey)
            let stored = (existing[competition.id] ?? []).filter { $0.season == season }
            guard Self.fixturesNeedRefresh(last: last, stored: stored, force: force, now: now) else {
                store.setSync(Self.fixturesCheckedKey(competition.id), date: now)
                continue
            }
            do {
                let fixtures = try await client.matches(code: code, season: season, competitionId: competition.id)
                report.footballDataRequests += 1
                store.replaceFixtures(fixtures, competitionId: competition.id, season: season)
                store.setSync(syncKey, date: now)
                store.setSync(Self.fixturesCheckedKey(competition.id), date: now)
                report.fixtureCompetitionsUpdated += 1
            } catch let error as FootballDataError {
                report.footballDataRequests += 1
                report.errors.append(error.localizedDescription)
                if error == .invalidKey { return }
            } catch {
                report.errors.append("Couldn't reach football-data.org (\(error.localizedDescription)).")
                return
            }

            // Current standings, only to detect point deductions; weekly is plenty.
            guard competition.effectiveRoundStyle == .league, !competition.cup else { continue }
            let fetched = store.standingsFetchedAt(code: code, season: season)
            if fetched == nil || now.timeIntervalSince(fetched!) > Self.deductionCheckInterval {
                if let rows = try? await client.currentStandings(code: code, season: season) {
                    store.setStandings(rows, code: code, season: season, at: now)
                }
                report.footballDataRequests += 1
            }
        }
    }

    /// Daily, or sooner when a match that should be over by now isn't marked final yet (match days). `force` (a
    /// league's own button) drops the 15-minute wait before re-checking such a match.
    static func fixturesNeedRefresh(last: Date?, stored: [Fixture], force: Bool = false, now: Date) -> Bool {
        guard let last else { return true }
        let age = now.timeIntervalSince(last)
        if age >= fixtureMaxAge { return true }
        guard force || age >= minimumInterval else { return false }
        let overdue = stored.contains { fixture in
            (fixture.status.isUpcoming || fixture.status.isLive) && fixture.utcDate.addingTimeInterval(2.5 * 3600) < now
        }
        return overdue
    }

    // MARK: YouTube

    /// How far back a channel is scanned: the earliest season start among the competitions it serves.
    func scanCutoff(forChannel channelKey: String, now: Date) -> Date {
        let cutoffs = config.competitions.filter { $0.sources.contains { $0.channel == channelKey } }
            .map { $0.scanCutoff(now: now) }
        return cutoffs.min() ?? Season.scanCutoff(forSeason: Season.year(containing: now))
    }

    func refreshVideos(
        key: String, channelKeys: [String], now: Date, report: inout RefreshReport
    ) async {
        let client = YouTubeClient(apiKey: key, http: http)
        // Only channels used by followed competitions and chosen sources. A channel shared with a followed
        // competition (CBS) is still scanned in full; the others' videos are simply not shown.
        let known = Set(store.videos().map(\.id))
        for channelKey in channelKeys {
            guard let channel = config.channels[channelKey] else { continue }
            let cutoff = scanCutoff(forChannel: channelKey, now: now)
            let syncKey = "yt:\(channelKey)"
            // A full scan reads the channel back to the season start: the first time, after the season rolls
            // over, or when the title rules for this channel change (so older videos of a new league are found).
            let fingerprint = scanFingerprint(forChannel: channelKey)
            let lastFull = store.syncDate(syncKey + ":full")
            let fullScan =
                lastFull == nil || lastFull! < cutoff || store.syncNote(syncKey + ":full") != fingerprint
            let since =
                fullScan
                ? cutoff : max(cutoff, (store.syncDate(syncKey) ?? cutoff).addingTimeInterval(-Self.incrementalOverlap))
            do {
                let uploads = try await client.uploads(playlistId: channel.uploadsPlaylistId, since: since)
                report.youTubeUnits += max(1, (uploads.count + 49) / 50)
                let highlights = uploads.compactMap { upload -> Video? in
                    guard parser.parse(title: upload.title, channelKey: channelKey) != nil else { return nil }
                    return Video(
                        id: upload.videoId, channelKey: channelKey, originalTitle: upload.title,
                        publishedAt: upload.publishedAt)
                }
                store.upsertVideos(highlights, seenAt: now, replacingChannel: fullScan ? channelKey : nil)
                report.newVideos += highlights.filter { !known.contains($0.id) }.count
                let newest = uploads.map(\.publishedAt).max() ?? store.syncDate(syncKey) ?? cutoff
                store.setSync(syncKey, date: newest)
                if fullScan { store.setSync(syncKey + ":full", date: now, note: fingerprint) }
                store.setSync(Self.channelCheckedKey(channelKey), date: now)
            } catch let error as YouTubeError {
                report.errors.append(error.localizedDescription)
                if error == .invalidKey || error == .quotaExceeded { return }
            } catch {
                report.errors.append("Couldn't reach YouTube (\(error.localizedDescription)).")
                return
            }
        }
        await recheckStoredVideos(client: client, channelKeys: Set(channelKeys), now: now, report: &report)
    }

    /// Looks up by ID the stored highlights that are due (unseen for 20 days, or with no length yet), 50 per
    /// unit: refreshes title, date and length, and drops videos that were deleted, made private or retitled
    /// into something that's no longer a highlight.
    func recheckStoredVideos(
        client: YouTubeClient, channelKeys: Set<String>, now: Date, report: inout RefreshReport
    ) async {
        let due = store.videosToRecheck(seenBefore: now.addingTimeInterval(-Self.recheckAge))
            .filter { channelKeys.contains($0.channelKey) }
        guard !due.isEmpty else { return }
        do {
            let details = try await client.videoDetails(videoIds: due.map(\.id))
            report.youTubeUnits += (due.count + 49) / 50
            var kept: [Video] = []
            var gone: Set<String> = []
            for video in due {
                guard let found = details[video.id],
                    parser.parse(title: found.title, channelKey: video.channelKey) != nil
                else {
                    gone.insert(video.id)
                    continue
                }
                kept.append(
                    Video(
                        id: video.id, channelKey: video.channelKey, originalTitle: found.title,
                        publishedAt: found.publishedAt ?? video.publishedAt, durationSeconds: found.durationSeconds))
            }
            store.upsertVideos(kept, seenAt: now)
            store.deleteVideos(gone)
        } catch {
            report.errors.append((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Changes whenever the rules that decide which of a channel's titles are highlights change.
    func scanFingerprint(forChannel channelKey: String) -> String {
        var parts = [config.channels[channelKey]?.titlePattern ?? ""]
        for competition in config.competitionsByPriority {
            for source in competition.sources where source.channel == channelKey {
                parts.append("\(competition.id)|\(source.label ?? "")|\(source.effectiveRole.rawValue)")
            }
        }
        // FNV-1a: stable across launches (unlike `hashValue`).
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in parts.joined(separator: "\n").utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
