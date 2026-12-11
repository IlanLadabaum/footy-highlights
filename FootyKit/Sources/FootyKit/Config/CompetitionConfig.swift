import Foundation

/// Static configuration: which competitions exist, where their highlights come from and how
/// to read the titles. Loaded from `competitions.json`, so adding a competition is a config change.
public struct AppConfig: Codable, Sendable {
    public var channels: [String: ChannelConfig]
    public var competitions: [CompetitionConfig]
    /// football-data `shortName` → name shown in the app (e.g. "Nottingham" → "Nottingham Forest").
    public var teamDisplayNames: [String: String]
    /// Normalised alias → normalised canonical name, used when matching video titles to fixtures.
    public var teamAliases: [String: String]

    public static func bundled() -> AppConfig {
        guard let url = Bundle.module.url(forResource: "competitions", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else { fatalError("competitions.json missing from FootyKit resources") }
        do {
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            fatalError("competitions.json is invalid: \(error)")
        }
    }

    public func competition(id: String) -> CompetitionConfig? {
        competitions.first { $0.id == id }
    }

    public var competitionsByPriority: [CompetitionConfig] {
        competitions.sorted { $0.priority < $1.priority }
    }
}

public struct ChannelConfig: Codable, Sendable, Hashable {
    public var channelId: String
    public var name: String
    /// Regex with named groups `home`, `away` and optionally `label` (the competition/round part).
    public var titlePattern: String
    /// If set, titles matching this are the extended cut. If nil, every match from this channel counts as one version.
    public var extendedPattern: String?
    /// The channel's original titles can contain spoilers (teasers or scores). They can flash in the player.
    public var spoilerProneTitles: Bool?
    /// Strip teaser prefixes like "LATE DRAMA ‼️ " from the home-team part.
    public var stripTeaserPrefix: Bool?
    /// Free-form titles with no fixed "Home v Away" format: `titlePattern` only selects the channel's highlights
    /// for this competition, and a video is matched to the fixture whose two teams the title names. Needs fixture
    /// data, so the channel isn't used without a football-data key.
    public var matchByMentions: Bool?
    /// Length limits (seconds) that tell a full highlight apart from clips, for channels that post both.
    public var minDurationSeconds: Int?
    public var maxDurationSeconds: Int?
    /// One line for Settings when a competition has more than one in-app source: language, coverage, spoilers.
    public var sourceNote: String?

    public var needsFixtureData: Bool { matchByMentions ?? false }

    /// The video's length is within this channel's limits (unknown length doesn't pass when there are limits).
    public func acceptsDuration(_ seconds: Int?) -> Bool {
        guard minDurationSeconds != nil || maxDurationSeconds != nil else { return true }
        guard let seconds else { return false }
        return seconds >= (minDurationSeconds ?? 0) && seconds <= (maxDurationSeconds ?? .max)
    }

    public var uploadsPlaylistId: String { "UU" + channelId.dropFirst(2) }
}

public enum SourceRole: String, Codable, Sendable {
    /// Plays in the app.
    case primary
    /// Can't be embedded; only offered as "Open on YouTube (may show score)" for matches without a primary video.
    case browserFallback
}

public struct SourceConfig: Codable, Sendable, Hashable {
    /// Key into `AppConfig.channels`.
    public var channel: String
    /// Regex applied to the title's `label` group. It may capture a `round` group. Nil = accept every parsed title.
    public var label: String?
    public var role: SourceRole?

    public var effectiveRole: SourceRole { role ?? .primary }
}

public enum RoundStyle: String, Codable, Sendable {
    case league
    case ucl
}

public enum TiebreakRule: String, Codable, Sendable {
    /// Points, goal difference, goals for, then head-to-head.
    case premierLeague
    /// Points, head-to-head (once the teams have met twice), then goal difference, goals for (La Liga, Serie A).
    case headToHeadFirst
    /// Points, goal difference, goals for, head-to-head, away goals.
    case bundesliga
    /// Points, goal difference, head-to-head, goals for.
    case ligue1
    /// Points, goal difference, goals for, away goals, wins, away wins (UCL league phase).
    case ucl
}

public struct CompetitionConfig: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var priority: Int
    /// Nil when football-data's free tier doesn't cover the competition.
    public var footballDataCode: String?
    /// Bzzoiro Sports Data league ID, for competitions football-data's free tier lacks (needs a Bzzoiro key).
    public var bzzoiroLeagueId: Int?
    public var roundStyle: RoundStyle?
    public var roundNoun: String?
    public var tiebreak: TiebreakRule?
    public var isCup: Bool?
    /// The season runs within one calendar year (NWSL: March to November) instead of August to May.
    public var seasonIsCalendarYear: Bool?
    public var sources: [SourceConfig]
    /// Table positions that lead somewhere (Europe, knockouts, promotion, relegation), by standard allocation.
    public var tableZones: [TableZone]?

    /// The zone a table position falls in, if any.
    public func zone(forPosition position: Int) -> TableZoneKind? {
        tableZones?.first { (($0.from)...($0.to)).contains(position) }?.kind
    }

    /// The API key this competition's fixtures and table come from, if any.
    public var fixtureKey: APIKeyKind? {
        if footballDataCode != nil { return .footballData }
        if bzzoiroLeagueId != nil { return .bzzoiro }
        return nil
    }

    /// Where its current standings (used to spot point deductions) are cached.
    public var standingsCode: String? {
        footballDataCode ?? bzzoiroLeagueId.map { "BZ\($0)" }
    }

    public var effectiveRoundStyle: RoundStyle { roundStyle ?? .league }
    public var cup: Bool { isCup ?? false }

    /// How far back the YouTube scan goes for this competition's current season.
    public func scanCutoff(now: Date) -> Date {
        if seasonIsCalendarYear ?? false { return Season.calendarYearCutoff(containing: now) }
        return Season.scanCutoff(forSeason: Season.year(containing: now))
    }

    /// Channels whose videos play in the app, in the default order (first = preferred).
    public var playableChannels: [String] { sources.filter { $0.effectiveRole == .primary }.map(\.channel) }

    /// The choices offered in Settings when there's more than one in-app source: every source as the first
    /// choice with the others as fallbacks, then each source on its own.
    public var sourceOrderOptions: [[String]] {
        let channels = playableChannels
        guard channels.count > 1 else { return [] }
        let ordered = channels.map { first in [first] + channels.filter { $0 != first } }
        return ordered + channels.map { [$0] }
    }
}

/// A run of table positions with the same outcome (e.g. 1–4: Champions League).
public struct TableZone: Codable, Sendable, Hashable {
    public var from: Int
    public var to: Int
    public var kind: TableZoneKind

    public init(from: Int, to: Int, kind: TableZoneKind) {
        self.from = from
        self.to = to
        self.kind = kind
    }
}

/// What a table position leads to. Good outcomes are shown in greens, bad ones in reds.
public enum TableZoneKind: String, Codable, Sendable, Hashable, CaseIterable {
    case championsLeague
    case championsLeagueQualifying
    case europaLeague
    case conferenceLeague
    case knockouts
    case knockoutPlayoff
    case playoffs
    case promotion
    case promotionPlayoff
    case relegationPlayoff
    case relegation
    case eliminated

    public var label: String {
        switch self {
        case .championsLeague: "Champions League"
        case .championsLeagueQualifying: "Champions League qualifying"
        case .europaLeague: "Europa League"
        case .conferenceLeague: "Conference League"
        case .knockouts: "Round of 16"
        case .knockoutPlayoff: "Knockout play-off"
        case .playoffs: "Playoffs"
        case .promotion: "Promotion"
        case .promotionPlayoff: "Promotion play-off"
        case .relegationPlayoff: "Relegation play-off"
        case .relegation: "Relegation"
        case .eliminated: "Eliminated"
        }
    }

    /// Green (good) or red (bad).
    public var isPositive: Bool {
        switch self {
        case .relegationPlayoff, .relegation, .eliminated: false
        default: true
        }
    }
}
