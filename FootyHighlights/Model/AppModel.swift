import FootyKit
import Foundation
import Observation

/// App-wide state: the local store, the data the screens show, keys and refresh status.
@MainActor
@Observable
final class AppModel {
    let config = AppConfig.bundled()
    let store: Store
    private let refresher: Refresher
    private let builder: LibraryBuilder
    private let keyManager = KeyManager()

    /// The app's single model (the App struct can be re-created; this can't).
    static let shared = AppModel()

    /// Off in the developer snapshot/test modes, so the main window doesn't refresh alongside them.
    static var automaticRefresh = true

    /// The main window's navigation stack.
    var path: [Route] = []
    /// What's playing, on the player screen or in the mini player. Nil when nothing is.
    var playback: PlaybackSession?
    /// Highlights waiting to play, in order. Persisted between launches.
    private(set) var queue: [MatchKey] = []
    private static let queueDefaultsKey = "queue"
    /// The queue as it was when it was last started. "Restore queue…" on the finished screen offers it again.
    private(set) var queueCheckpoint: [MatchKey] = []
    /// Competition IDs the user follows; nil until they've chosen (first launch asks).
    private(set) var enabledLeagues: Set<String>?
    private static let leaguesDefaultsKey = "enabledLeagues"
    /// Which cut a match shows when it has both (Settings → Advanced).
    private(set) var defaultCut: HighlightCut = .extended
    private static let defaultCutKey = "defaultCut"
    /// Competition ID → in-app sources in the viewer's order (Settings → Leagues). Missing = config order.
    private(set) var sourceOrder: [String: [String]] = [:]
    private static let sourceOrderKey = "sourceOrder"
    /// Showing a score (a match's checkbox or "Show All Scores") also marks the match watched (Settings → Advanced).
    private(set) var revealMarksWatched = false
    private static let revealMarksWatchedKey = "revealMarksWatched"

    private(set) var library = Library.empty
    private(set) var keys = APIKeys(youTube: nil, footballData: nil)
    private(set) var keySources: [APIKeyKind: KeySource] = [:]
    /// Any refresh is running or waiting its turn.
    var isRefreshing: Bool { activeRefreshes > 0 }
    private var activeRefreshes = 0
    /// A refresh is actually fetching (not skipped by the 15-minute rule): shows the "Loading highlights…" banner.
    private(set) var isLoadingHighlights = false
    /// League → number of refreshes (running or queued) that will fetch it: the tile's spinner.
    private var pendingLeagueCounts: [String: Int] = [:]
    /// An every-league refresh is running or queued: the toolbar's Refresh waits for it rather than queueing another.
    private(set) var isRefreshingAll = false
    /// Refreshes run one after another (football-data's requests go through one throttle); this is the last one.
    private var refreshChain: Task<Void, Never>?
    /// When each league was last fully checked (videos and fixtures/table). Shown on its tile.
    private(set) var leagueUpdated: [String: Date] = [:]
    /// Leagues checked on launch (Settings → Leagues); nil = the default (see `launchLeagues`).
    private(set) var launchLeagueChoice: [String]?
    static let launchLeaguesKey = "launchLeagues"
    static let maxLaunchLeagues = 10
    private(set) var lastRefresh: Date?
    private(set) var refreshErrors: [String] = []
    /// Set when a manual refresh was skipped because the data is fresh.
    private(set) var upToDateNotice = false
    private(set) var storeError: String?

    var hasYouTubeKey: Bool { !(keys.youTube ?? "").isEmpty }
    var hasFootballDataKey: Bool { !(keys.footballData ?? "").isEmpty }
    var hasBzzoiroKey: Bool { keys.value(.bzzoiro) != nil }

    /// Leagues whose fixtures and tables come from Bzzoiro (NWSL, WSL). They're off until a Bzzoiro key is saved.
    var bzzoiroLeagues: [CompetitionConfig] { config.competitionsByPriority.filter { $0.bzzoiroLeagueId != nil } }

    /// "NWSL and Women's Super League".
    var bzzoiroLeagueNames: String { Formatting.list(bzzoiroLeagues.map(\.name)) }

    /// The league can't be turned on yet: it needs a Bzzoiro key that isn't saved.
    func needsMissingKey(_ competitionId: String) -> Bool {
        config.competition(id: competitionId)?.bzzoiroLeagueId != nil && !hasBzzoiroKey
    }

    /// "a football-data.org key" / "a Bzzoiro key": what adds rounds and tables for this competition.
    func fixtureKeyName(_ competition: CompetitionConfig) -> String {
        competition.fixtureKey == .bzzoiro ? "a Bzzoiro Sports Data key" : "a football-data.org key"
    }

    fileprivate let defaults: UserDefaults

    init(store injected: Store? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var openError: String?
        let store =
            injected
            ?? {
                do {
                    return try Store()
                } catch {
                    // Fall back to memory so the app still works; only watched status is lost.
                    openError =
                        "Couldn't open the local database (\(error.localizedDescription)). Watched status won't be saved."
                    return try! Store(inMemory: true)  // swiftlint:disable:this force_try
                }
            }()
        storeError = openError
        self.store = store
        refresher = Refresher(config: config, store: store)
        builder = LibraryBuilder(config: config)
        reloadKeys()
        lastRefresh = refresher.lastRefresh
        enabledLeagues = defaults.stringArray(forKey: Self.leaguesDefaultsKey).map(Set.init)
        defaultCut = defaults.string(forKey: Self.defaultCutKey).flatMap(HighlightCut.init(rawValue:)) ?? .extended
        revealMarksWatched = defaults.bool(forKey: Self.revealMarksWatchedKey)
        sourceOrder = defaults.dictionary(forKey: Self.sourceOrderKey) as? [String: [String]] ?? [:]
        queue = (defaults.stringArray(forKey: Self.queueDefaultsKey) ?? []).compactMap(MatchKey.init(string:))
        launchLeagueChoice = defaults.stringArray(forKey: Self.launchLeaguesKey)
        rebuild()
    }

    // MARK: Data

    func rebuild() {
        library = builder.build(
            fixtures: store.fixtures(), videos: store.videos(), flags: store.flags(), options: libraryOptions)
        leagueUpdated = Dictionary(
            uniqueKeysWithValues: config.competitions.compactMap { competition in
                refresher.lastUpdated(competition.id, keys: keys, sourceOrder: sourceOrder).map { (competition.id, $0) }
            })
    }

    private var libraryOptions: LibraryOptions {
        LibraryOptions(
            defaultCut: defaultCut, sourceOrder: sourceOrder, cutChoices: store.cutChoices(),
            hasFixtureData: hasFootballDataKey)
    }

    private var enabledIds: Set<String> { Set(config.competitions.map(\.id).filter(isEnabled)) }

    /// The toolbar's Refresh (on the home page): every followed league not updated in the last 15 minutes.
    /// `force` (a new key, league or source) fetches them all.
    func refresh(force: Bool = false) async {
        if !force, isRefreshingAll { return }
        await queueRefresh(enabledIds, force: force, all: true)
    }

    /// A league's own button, and Refresh inside a league: always fetches that league (no 15-minute wait).
    func refreshLeague(_ competitionId: String) async {
        guard isEnabled(competitionId), !isRefreshing(competitionId) else { return }
        await queueRefresh([competitionId], force: true, all: false)
    }

    /// Launch: the leagues picked in Settings → Leagues, skipping any updated in the last 15 minutes.
    func refreshOnLaunch() async {
        guard !needsLeagueChoice else { return }  // the first-launch chooser fetches what's picked
        let ids = launchLeagues
        guard !ids.isEmpty else { return }
        await queueRefresh(ids, force: false, all: false)
    }

    /// The league whose screens are open (its rounds or one of its rounds); nil on the home page.
    var currentCompetitionId: String? {
        for route in path.reversed() {
            switch route {
            case .competition(let id): return id
            case .round(let id): return id.competitionId
            default: continue
            }
        }
        return nil
    }

    /// ⌘R and the toolbar's Refresh: inside a league only that league, otherwise every followed league.
    func refreshCurrent() async {
        if let id = currentCompetitionId { await refreshLeague(id) } else { await refresh() }
    }

    /// Whether ⌘R / the toolbar's Refresh can start (or queue) a refresh right now.
    var canRefreshCurrent: Bool {
        guard hasYouTubeKey else { return false }
        if let id = currentCompetitionId { return !isRefreshing(id) }
        return !isRefreshingAll
    }

    /// The league's tile shows a spinner: a refresh that fetches it is running or waiting its turn.
    func isRefreshing(_ competitionId: String) -> Bool { (pendingLeagueCounts[competitionId] ?? 0) > 0 }

    /// A refresh started while another runs waits its turn.
    private func queueRefresh(_ ids: Set<String>, force: Bool, all: Bool) async {
        guard hasYouTubeKey else { return }
        let due = refresher.dueLeagues(ids, keys: keys, sourceOrder: sourceOrder, force: force)
        guard !due.isEmpty else {
            upToDateNotice = true
            return
        }
        upToDateNotice = false
        activeRefreshes += 1
        if all { isRefreshingAll = true }
        for id in due { pendingLeagueCounts[id, default: 0] += 1 }
        let previous = refreshChain
        let task = Task { @MainActor in
            await previous?.value
            await self.runRefresh(ids, force: force)
        }
        refreshChain = task
        await task.value
        for id in due { pendingLeagueCounts[id, default: 1] -= 1 }
        pendingLeagueCounts = pendingLeagueCounts.filter { $0.value > 0 }
        if all { isRefreshingAll = false }
        activeRefreshes -= 1
    }

    private func runRefresh(_ ids: Set<String>, force: Bool) async {
        // Re-checked now: a refresh that ran while this one waited may have updated these leagues already.
        let enabled = enabledIds
        let due = refresher.dueLeagues(ids.intersection(enabled), keys: keys, sourceOrder: sourceOrder, force: force)
        guard !due.isEmpty else { return }
        isLoadingHighlights = true
        defer { isLoadingHighlights = false }
        let report = await refresher.refresh(
            keys: keys, enabled: enabled, only: due, sourceOrder: sourceOrder, force: force)
        if !report.skipped { refreshErrors = report.errors }
        lastRefresh = refresher.lastRefresh
        rebuild()
    }

    #if DEBUG
        /// Snapshot mode: show the "Loading highlights…" banner without a refresh.
        func showLoadingBannerForSnapshot() { isLoadingHighlights = true }
    #endif

    // MARK: Keys

    func reloadKeys() {
        let loaded = keyManager.load()
        keys = loaded.keys
        keySources = loaded.sources
    }

    func saveKey(_ kind: APIKeyKind, value: String) async {
        keyManager.save(kind, value: value)
        reloadKeys()
        // New key: fetch straight away rather than waiting out the 15-minute rule.
        await refresh(force: true)
    }

    // MARK: Flags

    /// Returns the previous values so the caller can register an undo.
    @discardableResult
    func setWatched(_ entries: [MatchEntry], _ watched: Bool) -> [MatchKey: MatchFlags] {
        let keys = entries.flatMap(\.flagKeys)
        guard !keys.isEmpty else { return [:] }
        let previous = store.setFlags(keys, watched: watched)
        rebuild()
        return previous
    }

    @discardableResult
    func setRevealed(_ entry: MatchEntry, _ revealed: Bool) -> [MatchKey: MatchFlags] {
        let previous = store.setFlags(entry.flagKeys, watched: watchedOnReveal(revealed), revealed: revealed)
        rebuild()
        return previous
    }

    /// Finished matches in the round whose score can be revealed.
    func revealableMatches(in round: Round) -> [MatchEntry] {
        round.matches.filter { $0.fixture?.score != nil && $0.fixture?.status.isFinal == true }
    }

    /// "Update table with all scores": reveals (or hides again) every finished match in the round.
    @discardableResult
    func setAllRevealed(in round: Round, _ revealed: Bool) -> [MatchKey: MatchFlags] {
        let keys = revealableMatches(in: round).flatMap(\.flagKeys)
        guard !keys.isEmpty else { return [:] }
        let previous = store.setFlags(keys, watched: watchedOnReveal(revealed), revealed: revealed)
        rebuild()
        return previous
    }

    /// Showing a score marks the match watched when the setting is on; hiding it again leaves watched alone.
    private func watchedOnReveal(_ revealed: Bool) -> Bool? {
        revealed && revealMarksWatched ? true : nil
    }

    func setRevealMarksWatched(_ on: Bool) {
        revealMarksWatched = on
        defaults.set(on, forKey: Self.revealMarksWatchedKey)
    }

    func revealFirstLeg(_ info: FirstLegInfo) {
        store.setFlags([.fixture(info.fixture.id)], revealed: true)
        rebuild()
    }

    func restore(_ previous: [MatchKey: MatchFlags]) {
        store.restoreFlags(previous)
        rebuild()
    }

    // MARK: Highlight cuts and sources

    /// The extended / normal toggle on a match row. Remembered per match.
    func setCut(_ entry: MatchEntry, _ cut: HighlightCut) {
        store.setCut(cut, for: entry.id)
        rebuild()
    }

    func setDefaultCut(_ cut: HighlightCut) {
        defaultCut = cut
        defaults.set(cut.rawValue, forKey: Self.defaultCutKey)
        rebuild()
    }

    /// The competition's in-app sources in the viewer's order.
    func sources(for competition: CompetitionConfig) -> [String] {
        sourceOrder[competition.id] ?? competition.playableChannels
    }

    /// A newly used source is fetched straight away.
    func setSources(_ order: [String], for competition: CompetitionConfig) {
        let added = !Set(order).isSubset(of: Set(sources(for: competition)))
        sourceOrder[competition.id] = order
        defaults.set(sourceOrder, forKey: Self.sourceOrderKey)
        rebuild()
        if added, hasYouTubeKey { Task { await refreshLeague(competition.id) } }
    }

    // MARK: Leagues

    var needsLeagueChoice: Bool { enabledLeagues == nil }

    /// Followed, and not waiting on a missing Bzzoiro key.
    func isEnabled(_ competitionId: String) -> Bool {
        (enabledLeagues?.contains(competitionId) ?? true) && !needsMissingKey(competitionId)
    }

    /// Stores a key without refreshing (the caller refreshes, e.g. by choosing leagues).
    func storeKey(_ kind: APIKeyKind, value: String) {
        keyManager.save(kind, value: value)
        reloadKeys()
    }

    /// The key prompt's Save (Settings / home page): stores the Bzzoiro key, turns the leagues on and fetches them.
    func saveBzzoiroKey(_ value: String, enabling ids: Set<String>) async {
        storeKey(.bzzoiro, value: value)
        if !ids.isEmpty {
            let current = enabledLeagues ?? []
            enabledLeagues = current.union(ids)
            defaults.set(Array(enabledLeagues!).sorted(), forKey: Self.leaguesDefaultsKey)
        }
        rebuild()
        await queueRefresh(Set(bzzoiroLeagues.map(\.id)).filter(isEnabled), force: true, all: false)
    }

    /// Home page competitions: only followed leagues.
    var visibleCompetitions: [CompetitionSummary] { library.competitions.filter { isEnabled($0.id) } }

    /// Turning a league off stops fetching it; turning one on fetches it straight away.
    func setLeagues(_ ids: Set<String>) {
        let added = enabledLeagues == nil ? ids : ids.subtracting(enabledLeagues ?? [])
        enabledLeagues = ids
        defaults.set(Array(ids).sorted(), forKey: Self.leaguesDefaultsKey)
        rebuild()
        let fetch = added.filter(isEnabled)
        if !fetch.isEmpty, hasYouTubeKey { Task { await queueRefresh(fetch, force: true, all: false) } }
    }

    func setLeague(_ competitionId: String, enabled: Bool) {
        var ids = enabledLeagues ?? Set(config.competitions.map(\.id))
        if enabled { ids.insert(competitionId) } else { ids.remove(competitionId) }
        setLeagues(ids)
    }

    // MARK: Queue

    /// Queued entries that still exist and can play, in queue order.
    var queuedEntries: [MatchEntry] {
        queue.compactMap { entry($0) }.filter(\.isPlayable)
    }

    func isQueued(_ entry: MatchEntry) -> Bool { queue.contains(entry.id) }

    /// Adding to the queue doesn't mark anything watched; that happens when the player reaches it.
    func enqueue(_ entry: MatchEntry) {
        guard entry.isPlayable, !queue.contains(entry.id) else { return }
        queue.append(entry.id)
        saveQueue()
    }

    func dequeue(_ key: MatchKey) {
        queue.removeAll { $0 == key }
        saveQueue()
    }

    func toggleQueued(_ entry: MatchEntry) {
        if isQueued(entry) {
            dequeue(entry.id)
        } else {
            enqueue(entry)
        }
    }

    /// Reorders using offsets into `queuedEntries` (what the queue list shows).
    func moveQueue(from source: IndexSet, to destination: Int) {
        var keys = queuedEntries.map(\.id)
        keys.move(fromOffsets: source, toOffset: destination)
        queue = keys
        saveQueue()
    }

    func clearQueue() {
        queue = []
        saveQueue()
    }

    /// Takes the next playable highlight off the queue and marks it watched (the player has reached it).
    func popQueue() -> MatchEntry? {
        while let key = queue.first {
            queue.removeFirst()
            saveQueue()
            if let next = entry(key), next.isPlayable {
                setWatched([next], true)
                return entry(key)
            }
        }
        return nil
    }

    /// Queues the round's unwatched highlights in the order they're listed (chronological). Returns how many were added.
    @discardableResult
    func queueAllUnwatched(in round: Round) -> Int {
        let added = round.matches.filter { $0.isUnwatched && !queue.contains($0.id) }
        queue += added.map(\.id)
        saveQueue()
        return added.count
    }

    func startQueue() {
        guard !queuedEntries.isEmpty else { return }
        if path.last == .queue { return }
        queueCheckpoint = queuedEntries.map(\.id)
        path.append(.queue)
    }

    /// The checkpoint's matches that still exist and can play, in the order they were queued.
    var checkpointEntries: [MatchEntry] {
        queueCheckpoint.compactMap { entry($0) }.filter(\.isPlayable)
    }

    /// "Restore queue": puts the checkpoint back from `key` onward, ahead of anything queued since,
    /// and marks those matches unwatched (they played while nobody was watching).
    func restoreQueue(from key: MatchKey) {
        let entries = checkpointEntries
        guard let start = entries.firstIndex(where: { $0.id == key }) else { return }
        let restored = entries[start...].map(\.id)
        queue = restored + queue.filter { !restored.contains($0) }
        saveQueue()
        setWatched(entries[start...].filter(\.flags.watched), false)
    }

    private func saveQueue() {
        defaults.set(queue.map(\.description), forKey: Self.queueDefaultsKey)
    }

    // MARK: Tables

    struct RoundTable {
        var rows: [StandingsEntry]
        var revealedCount: Int
        /// Teams with a point deduction this season (detected, not applied; see DEVIATIONS D12).
        var deductionNotes: [String]
    }

    /// The table as it stood before the round, plus the results the user revealed in this round.
    func table(for round: Round) -> RoundTable? {
        guard let cutoff = round.earliestKickoff,
            let competition = config.competition(id: round.id.competitionId),
            let season = round.matches.compactMap(\.fixture).first?.season
        else { return nil }
        let fixtures = (library.fixturesByCompetition[competition.id] ?? []).filter { $0.season == season }
        let revealed = Set(round.matches.filter { $0.flags.revealed }.compactMap(\.fixture?.id))
        let names = TeamNames(config: config)
        let calculator = StandingsCalculator(rule: competition.tiebreak ?? .premierLeague) {
            names.displayName(for: $0)
        }
        let rows = calculator.table(fixtures: fixtures, before: cutoff, applying: revealed)
        let deductions = competition.footballDataCode.map { store.deductions(code: $0, season: season) } ?? [:]
        let notes = rows.compactMap { row -> String? in
            guard let points = deductions[row.team.id] else { return nil }
            return
                "\(names.displayName(for: row.team)) had \(points) point\(points == 1 ? "" : "s") deducted this season (not included)."
        }
        let applied = revealed.filter { id in
            fixtures.contains { $0.id == id && $0.utcDate >= cutoff && $0.status.isFinal }
        }
        return RoundTable(rows: rows, revealedCount: applied.count, deductionNotes: notes)
    }

    /// A team's previous results in this round's competition: only what the round's table counts. Newest first.
    func teamResults(_ teamId: Int, round: Round) -> [Fixture] {
        guard let cutoff = round.earliestKickoff,
            let season = round.matches.compactMap(\.fixture).first?.season
        else { return [] }
        let fixtures = (library.fixturesByCompetition[round.id.competitionId] ?? []).filter { $0.season == season }
        let revealed = Set(round.matches.filter { $0.flags.revealed }.compactMap(\.fixture?.id))
        return TeamResults.results(for: teamId, in: fixtures, before: cutoff, applying: revealed)
    }

    func displayName(_ team: Team) -> String {
        TeamNames(config: config).displayName(for: team)
    }

    // MARK: Lookups

    func entry(_ key: MatchKey) -> MatchEntry? {
        for competition in library.competitions {
            for round in competition.rounds {
                if let entry = round.matches.first(where: { $0.id == key }) { return entry }
            }
        }
        return nil
    }

    func channelName(_ video: Video) -> String {
        config.channels[video.channelKey]?.name ?? "YouTube"
    }
}

// MARK: Launch leagues

extension AppModel {
    /// Followed leagues in home-page (priority) order.
    var followedLeagues: [CompetitionConfig] { config.competitionsByPriority.filter { isEnabled($0.id) } }

    /// Leagues checked on launch: the viewer's pick, or by default every followed league while there are at most
    /// ten (above ten, the first ten in home-page order).
    var launchLeagues: Set<String> {
        let followed = followedLeagues.map(\.id)
        if let choice = launchLeagueChoice {
            return Set(choice).intersection(followed)
        }
        return Set(followed.prefix(Self.maxLaunchLeagues))
    }

    func setLaunchLeague(_ competitionId: String, _ on: Bool) {
        var ids = launchLeagues
        if on {
            guard ids.count < Self.maxLaunchLeagues else { return }
            ids.insert(competitionId)
        } else {
            ids.remove(competitionId)
        }
        let ordered = followedLeagues.map(\.id).filter(ids.contains)
        launchLeagueChoice = ordered
        defaults.set(ordered, forKey: Self.launchLeaguesKey)
    }
}
