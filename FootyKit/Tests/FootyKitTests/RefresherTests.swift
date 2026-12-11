import Foundation
import Testing

@testable import FootyKit

@MainActor
struct RefresherTests {
    @Test func recheckRefreshesKeptVideosAndDropsMissingOnes() async throws {
        let store = try Store(inMemory: true)
        let now = TestData.date("2026-12-10T12:00:00Z")
        let old = now.addingTimeInterval(-25 * 86_400)
        store.upsertVideos(
            [
                Video(
                    id: "kept", channelKey: "nwsl", originalTitle: "FULL HIGHLIGHTS | A vs. B",
                    publishedAt: old, durationSeconds: 500),
                Video(
                    id: "gone", channelKey: "nwsl", originalTitle: "FULL HIGHLIGHTS | C vs. D",
                    publishedAt: old, durationSeconds: 500),
                Video(
                    id: "fresh", channelKey: "nwsl", originalTitle: "FULL HIGHLIGHTS | E vs. F",
                    publishedAt: now, durationSeconds: 500),
            ], seenAt: old)
        store.upsertVideos(
            [
                Video(
                    id: "fresh", channelKey: "nwsl", originalTitle: "FULL HIGHLIGHTS | E vs. F", publishedAt: now,
                    durationSeconds: 500)
            ], seenAt: now)
        let body = Data(
            #"{"items":[{"id":"kept","snippet":{"title":"FULL HIGHLIGHTS | A vs. B FC","publishedAt":"2026-11-15T20:00:00Z"},"contentDetails":{"duration":"PT9M30S"}}]}"#
                .utf8)
        let http = FakeHTTP([(200, body, [:])])
        let refresher = Refresher(config: TestData.config, store: store, http: http)
        var report = RefreshReport()
        await refresher.recheckStoredVideos(
            client: YouTubeClient(apiKey: "k", http: http), channelKeys: ["nwsl"], now: now, report: &report)

        // Only the two due videos were looked up, in one call.
        #expect(http.requests.count == 1)
        let query = URLComponents(url: http.requests[0].url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let ids = query.first { $0.name == "id" }?.value?.split(separator: ",").map(String.init) ?? []
        #expect(Set(ids) == ["kept", "gone"])
        #expect(report.youTubeUnits == 1)
        let videos = Dictionary(uniqueKeysWithValues: store.videos().map { ($0.id, $0) })
        #expect(Set(videos.keys) == ["kept", "fresh"])
        #expect(videos["kept"]?.originalTitle == "FULL HIGHLIGHTS | A vs. B FC")
        #expect(videos["kept"]?.durationSeconds == 570)
        #expect(store.videosToRecheck(seenBefore: now.addingTimeInterval(-Refresher.recheckAge)).isEmpty)
    }

    @Test func scanFingerprintChangesWithTheChannelsRules() throws {
        let store = try Store(inMemory: true)
        var config = TestData.config
        let before = Refresher(config: config, store: store).scanFingerprint(forChannel: "cbs")
        #expect(before == Refresher(config: config, store: store).scanFingerprint(forChannel: "cbs"))
        let index = config.competitions.firstIndex { $0.id == "SERIEA" }!
        config.competitions[index].sources[0].label = "^Serie A( TIM)?$"
        #expect(Refresher(config: config, store: store).scanFingerprint(forChannel: "cbs") != before)
        #expect(
            Refresher(config: config, store: store).scanFingerprint(forChannel: "nbc")
                == Refresher(config: TestData.config, store: store).scanFingerprint(forChannel: "nbc"))
    }

    @Test func aLeagueIsUpdatedOnlyWhenItsChannelsAndFixturesAreBothChecked() throws {
        let store = try Store(inMemory: true)
        let now = TestData.date("2026-12-10T12:00:00Z")
        let refresher = Refresher(config: TestData.config, store: store)
        let keys = APIKeys(youTube: "y", footballData: "f")
        let serieA = TestData.config.competition(id: "SERIEA")!
        let channels = refresher.channels(for: serieA, keys: keys, sourceOrder: [:])
        #expect(!channels.isEmpty)
        #expect(refresher.lastUpdated("SERIEA", keys: keys) == nil)

        // A scan for another league on the same channels pre-loads the videos, but the table isn't checked yet.
        for channel in channels {
            store.setSync(Refresher.channelCheckedKey(channel), date: now.addingTimeInterval(-60))
        }
        #expect(refresher.lastUpdated("SERIEA", keys: keys) == nil)
        #expect(refresher.dueLeagues(["SERIEA"], keys: keys, now: now) == ["SERIEA"])

        store.setSync(Refresher.fixturesCheckedKey("SERIEA"), date: now.addingTimeInterval(-120))
        #expect(refresher.lastUpdated("SERIEA", keys: keys) == now.addingTimeInterval(-120))
        // Updated 2 minutes ago: the global refresh skips it, its own button doesn't.
        #expect(refresher.dueLeagues(["SERIEA"], keys: keys, now: now).isEmpty)
        #expect(refresher.dueLeagues(["SERIEA"], keys: keys, force: true, now: now) == ["SERIEA"])
        #expect(refresher.dueLeagues(["SERIEA"], keys: keys, now: now.addingTimeInterval(20 * 60)) == ["SERIEA"])

        // Without a football-data key there's no table to check: the channels alone count.
        let videoOnly = APIKeys(youTube: "y", footballData: nil)
        let videoChannels = refresher.channels(for: serieA, keys: videoOnly, sourceOrder: [:])
        for channel in videoChannels {
            store.setSync(Refresher.channelCheckedKey(channel), date: now.addingTimeInterval(-60))
        }
        #expect(refresher.lastUpdated("SERIEA", keys: videoOnly) == now.addingTimeInterval(-60))
    }

    @Test func aLeaguesOwnButtonRechecksOverdueMatchesWithoutTheFifteenMinuteWait() {
        let now = TestData.date("2026-10-10T20:00:00Z")
        let overdue = TestData.fixture(
            2, TestData.team(1, "A"), TestData.team(2, "B"), "2026-10-10T14:00:00Z", status: .timed, score: nil)
        let last = now.addingTimeInterval(-300)
        #expect(!Refresher.fixturesNeedRefresh(last: last, stored: [overdue], now: now))
        #expect(Refresher.fixturesNeedRefresh(last: last, stored: [overdue], force: true, now: now))
    }
}
