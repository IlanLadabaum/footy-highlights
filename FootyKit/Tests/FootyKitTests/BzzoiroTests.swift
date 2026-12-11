import Foundation
import Testing

@testable import FootyKit

struct BzzoiroTests {
    /// Synthetic events in Bzzoiro's shape (past-season style data, no real results).
    static func event(
        _ id: Int, _ date: String, stage: String = "regular-season", round: Int? = 1, status: String = "finished",
        home: (Int, String) = (1, "Alpha FC"), away: (Int, String) = (2, "Beta FC"), score: (Int, Int)? = (2, 1),
        penalties: (Int, Int)? = nil
    ) -> [String: Any?] {
        [
            "id": id, "event_date": date, "status": status, "stage": stage, "round_number": round,
            "home_team": home.1, "away_team": away.1, "home_team_id": home.0, "away_team_id": away.0,
            "home_score": score?.0, "away_score": score?.1, "extra_time_score": nil,
            "penalty_shootout": penalties.map { ["home": $0.0, "away": $0.1] }, "current_minute": nil,
        ]
    }

    static func page(_ events: [[String: Any?]], next: String? = nil) -> Data {
        let cleaned = events.map { $0.mapValues { value -> Any in value ?? NSNull() } }
        let nextValue: Any = next ?? NSNull()
        return try! JSONSerialization.data(withJSONObject: ["next": nextValue, "results": cleaned])
    }

    @Test func numberedLeagueKeepsMatchdaysAndOffsetsIds() async throws {
        let http = FakeHTTP([
            (
                200,
                Self.page([
                    Self.event(10, "2025-09-06T11:30:00+00:00", round: 1),
                    Self.event(11, "2025-09-13T11:30:00+00:00", round: 2, status: "notstarted", score: nil),
                ]), [:]
            )
        ])
        let client = BzzoiroClient(apiKey: "token", http: http)
        let fixtures = try await client.fixtures(
            leagueId: 115, season: .init(id: 9, year: 2025), competitionId: "WSL")
        #expect(fixtures.map(\.matchday) == [1, 2])
        #expect(fixtures[0].id == 10 + BzzoiroClient.idOffset)
        #expect(fixtures[0].home.id == 1 + BzzoiroClient.idOffset)
        #expect(fixtures[0].status == .finished && fixtures[0].score?.goals == ScorePair(home: 2, away: 1))
        #expect(fixtures[1].status == .scheduled && fixtures[1].score == nil)
        #expect(http.requests[0].value(forHTTPHeaderField: "Authorization") == "Token token")
        let query = URLComponents(url: http.requests[0].url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.contains(URLQueryItem(name: "season_id", value: "9")))
    }

    @Test func leagueWithoutMatchdaysGetsNoneAndKnockoutsAreNamed() {
        let events = [
            Self.event(1, "2025-05-03T19:00:00Z", stage: "league-phase", round: 1),
            Self.event(2, "2025-05-10T19:00:00Z", stage: "league-phase", round: 1),
            Self.event(3, "2025-11-08T19:00:00Z", stage: "quarterfinals", round: 27, penalties: (4, 3)),
        ]
        let data = Self.page(events)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            BzzoiroClient.parseDate(try decoder.singleValueContainer().decode(String.self))!
        }
        let parsed = try! decoder.decode(BzzoiroClient.EventsPage.self, from: data).results
        let fixtures = BzzoiroClient.fixtures(from: parsed, competitionId: "NWSL", season: 2025)
        #expect(fixtures.map(\.matchday) == [nil, nil, nil])
        #expect(fixtures.map(\.stage) == ["REGULAR_SEASON", "REGULAR_SEASON", "QUARTERFINALS"])
        #expect(fixtures[2].score?.duration == .penaltyShootout)
    }

    @Test func rejectedTokenIsReported() async {
        let http = FakeHTTP([(401, Data(#"{"error":"authentication required"}"#.utf8), [:])])
        await #expect(throws: BzzoiroError.invalidKey) {
            _ = try await BzzoiroClient(apiKey: "bad", http: http).currentSeason(leagueId: 72)
        }
    }

    @Test func fixturesWithoutMatchdaysAreGroupedByWeekend() {
        let team = { (id: Int, name: String) in Team(id: id, name: name, shortName: name, tla: "") }
        let fixture = { (id: Int, date: String, home: Team, away: Team) in
            Fixture(
                id: id, competitionId: "NWSL", season: 2025, utcDate: TestData.date(date), status: .finished,
                stage: "REGULAR_SEASON", matchday: nil, home: home, away: away,
                score: MatchScore(goals: ScorePair(home: 1, away: 0)))
        }
        let gotham = team(1, "NJ/NY Gotham FC")
        let reign = team(2, "Seattle Reign FC")
        let pride = team(3, "Orlando Pride")
        let spirit = team(4, "Washington Spirit")
        let fixtures = [
            fixture(1, "2025-05-03T19:00:00Z", gotham, reign),  // Saturday
            fixture(2, "2025-05-04T19:00:00Z", pride, spirit),  // Sunday
            fixture(3, "2025-05-07T23:00:00Z", gotham, pride),  // Wednesday
        ]
        let video = Video(
            id: "v1", channelKey: "nwsl", originalTitle: "FULL HIGHLIGHTS | Gotham FC vs. Seattle Reign",
            publishedAt: TestData.date("2025-05-04T02:00:00Z"), durationSeconds: 560)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let library = LibraryBuilder(config: TestData.config, calendar: utc).build(
            fixtures: fixtures, videos: [video], flags: [:], now: TestData.date("2025-05-20T00:00:00Z"))
        let nwsl = library.competition("NWSL")!
        #expect(nwsl.usesFixtureData)
        #expect(nwsl.rounds.map(\.name) == ["Midweek of 7 May", "Weekend of 3–4 May"])
        #expect(nwsl.rounds.map(\.layout) == [.withTable, .withTable])
        let weekend = nwsl.rounds[1]
        #expect(weekend.matches.map(\.homeName) == ["Gotham FC", "Orlando Pride"])
        #expect(weekend.matches[0].isPlayable)
        #expect(weekend.matches[1].availability == .noHighlights)
    }
}
