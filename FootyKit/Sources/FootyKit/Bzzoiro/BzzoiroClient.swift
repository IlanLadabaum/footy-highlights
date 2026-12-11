import Foundation

public enum BzzoiroError: Error, LocalizedError, Equatable {
    case invalidKey
    case rateLimited
    case http(status: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidKey: "Bzzoiro rejected the API key. Check it in Settings."
        case .rateLimited: "The Bzzoiro key's daily limit is used up. Try again tomorrow."
        case .http(let status): "Bzzoiro request failed (\(status))."
        }
    }
}

/// Bzzoiro Sports Data (sports.bzzoiro.com), free tier: fixtures, results and tables for leagues football-data's
/// free tier doesn't cover. Each user brings their own token (its terms forbid sharing one). 7,500 requests/day.
public struct BzzoiroClient: Sendable {
    /// Bzzoiro IDs are offset so they can never collide with football-data fixture or team IDs
    /// (watched / revealed flags are keyed by fixture ID).
    public static let idOffset = 2_000_000_000

    let apiKey: String
    let http: HTTPClient
    let base = URL(string: "https://sports.bzzoiro.com/api/v2/")!

    public init(apiKey: String, http: HTTPClient = URLSessionHTTPClient()) {
        self.apiKey = apiKey
        self.http = http
    }

    public struct SeasonInfo: Sendable, Equatable {
        public var id: Int
        /// The season's starting year (2026 = the 2026 NWSL season, or the WSL's 2026-27).
        public var year: Int
    }

    /// The league's current season (1 request).
    public func currentSeason(leagueId: Int) async throws -> SeasonInfo? {
        let league: LeagueBody = try await get("leagues/\(leagueId)/", query: [:])
        return league.currentSeason.map { SeasonInfo(id: $0.id, year: $0.year) }
    }

    /// Every match of the season (200 per request; a season is 1–2 requests).
    public func fixtures(leagueId: Int, season: SeasonInfo, competitionId: String) async throws -> [Fixture] {
        var events: [Event] = []
        var offset = 0
        while true {
            let page: EventsPage = try await get(
                "events/",
                query: [
                    "league_id": String(leagueId), "season_id": String(season.id), "limit": "200",
                    "offset": String(offset),
                ])
            events += page.results
            guard page.next != nil, !page.results.isEmpty else { break }
            offset += page.results.count
        }
        return Self.fixtures(from: events, competitionId: competitionId, season: season.year)
    }

    /// The current table, only to spot point deductions (1 request).
    public func currentStandings(leagueId: Int) async throws -> [StandingsRow] {
        let body: StandingsBody = try await get("leagues/\(leagueId)/standings/", query: [:])
        return body.standings.map {
            StandingsRow(teamId: $0.teamId + Self.idOffset, won: $0.won, draw: $0.drawn, points: $0.pts)
        }
    }

    static func fixtures(from events: [Event], competitionId: String, season: Int) -> [Fixture] {
        // A league without matchday numbers (NWSL) lists every regular-season match as round 1: treat that as
        // "no matchday", so its rounds are grouped by date instead.
        let regular = events.filter { !isKnockout($0.stage) }
        let numbered = Set(regular.compactMap(\.roundNumber)).count > 1
        return events.map { event in
            let knockout = isKnockout(event.stage)
            let stage = knockout ? event.stage.uppercased().replacingOccurrences(of: "-", with: "_") : "REGULAR_SEASON"
            let status = Self.status(event)
            var score: MatchScore?
            if status.isFinal, let home = event.homeScore, let away = event.awayScore {
                let penalties = event.penaltyShootout.flatMap { pair -> ScorePair? in
                    guard let home = pair.home, let away = pair.away else { return nil }
                    return ScorePair(home: home, away: away)
                }
                let extraTime = event.extraTimeScore.map { $0.home != nil || $0.away != nil } ?? false
                score = MatchScore(
                    goals: ScorePair(home: home, away: away), penalties: penalties,
                    duration: penalties != nil ? .penaltyShootout : extraTime ? .extraTime : .regular)
            }
            return Fixture(
                id: event.id + idOffset, competitionId: competitionId, season: season, utcDate: event.date,
                status: status, stage: stage, matchday: knockout ? nil : (numbered ? event.roundNumber : nil),
                home: Team(id: event.homeTeamId + idOffset, name: event.homeTeam, shortName: event.homeTeam, tla: ""),
                away: Team(id: event.awayTeamId + idOffset, name: event.awayTeam, shortName: event.awayTeam, tla: ""),
                score: score)
        }
    }

    static func isKnockout(_ stage: String) -> Bool {
        !["league-phase", "regular-season", "group-stage"].contains(stage)
    }

    static func status(_ event: Event) -> MatchStatus {
        switch event.status {
        case "notstarted": .scheduled
        case "finished": .finished
        case "postponed": .postponed
        case "cancelled", "canceled": .cancelled
        case "awarded": .awarded
        case "suspended", "interrupted", "abandoned": .suspended
        default: event.currentMinute != nil ? .inPlay : .unknown
        }
    }

    private func get<T: Decodable>(_ path: String, query: [String: String]) async throws -> T {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var request = URLRequest(url: components.url!)
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        let (data, response) = try await http.send(request)
        switch response.statusCode {
        case 200: break
        case 401, 403: throw BzzoiroError.invalidKey
        case 429: throw BzzoiroError.rateLimited
        default: throw BzzoiroError.http(status: response.statusCode)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = Self.parseDate(text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: text))
        }
        return try decoder.decode(T.self, from: data)
    }

    /// "2026-11-22T01:00:00+00:00", with or without fractional seconds.
    static func parseDate(_ text: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    // MARK: Response shapes (only the fields used)

    struct LeagueBody: Decodable {
        struct Season: Decodable {
            var id: Int
            var year: Int
        }
        var currentSeason: Season?
        enum CodingKeys: String, CodingKey { case currentSeason = "current_season" }
    }

    struct EventsPage: Decodable {
        var next: String?
        var results: [Event]
    }

    struct OptionalPair: Decodable {
        var home: Int?
        var away: Int?
    }

    struct Event: Decodable {
        var id: Int
        var date: Date
        var status: String
        var stage: String
        var roundNumber: Int?
        var homeTeam: String
        var awayTeam: String
        var homeTeamId: Int
        var awayTeamId: Int
        var homeScore: Int?
        var awayScore: Int?
        var extraTimeScore: OptionalPair?
        var penaltyShootout: OptionalPair?
        var currentMinute: Int?

        enum CodingKeys: String, CodingKey {
            case id, status, stage
            case date = "event_date"
            case roundNumber = "round_number"
            case homeTeam = "home_team"
            case awayTeam = "away_team"
            case homeTeamId = "home_team_id"
            case awayTeamId = "away_team_id"
            case homeScore = "home_score"
            case awayScore = "away_score"
            case extraTimeScore = "extra_time_score"
            case penaltyShootout = "penalty_shootout"
            case currentMinute = "current_minute"
        }
    }

    struct StandingsBody: Decodable {
        struct Row: Decodable {
            var teamId: Int
            var won: Int
            var drawn: Int
            var pts: Int
            enum CodingKeys: String, CodingKey {
                case won, drawn, pts
                case teamId = "team_id"
            }
        }
        var standings: [Row]
    }
}
