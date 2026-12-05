import Foundation
import XCTest

@testable import HAoMusic

/// Phase 6 (Coda 0.1.5 N3 + N5): aggregate home + explore. Pure logic
/// only — no singletons with network, no audio. Models are
/// MainActor-isolated; values are pulled out before asserting, never
/// awaited inside an XCTAssert (see the DownloadPhase2Tests lesson).
@MainActor
final class Phase6AggregateHomeExploreTests: XCTestCase {

    // MARK: - Builders (same shape as AggregateSearchTests)

    private func makeTrack(id: Int, name: String = "歌") -> Track {
        let song = ProviderSong(id: id, name: name, artists: "歌手",
                                album: "专辑", coverURL: nil, duration: 180, source: .netease)
        return Track(id: id, song: song, artists: [ArtistRef(id: 0, name: "歌手")],
                     album: AlbumRef(id: 0, name: "专辑", picUrl: nil))
    }

    private func makePlaylist(id: Int, name: String) throws -> PlaylistSummary {
        try JSONDecoder().decode(PlaylistSummary.self, from: Data(#"{"id":\#(id),"name":"\#(name)"}"#.utf8))
    }

    private func makeToplist(id: Int, name: String) throws -> ToplistItem {
        try JSONDecoder().decode(ToplistItem.self, from: Data(#"{"id":\#(id),"name":"\#(name)"}"#.utf8))
    }

    private func makeRadar(id: Int, title: String) -> HomeViewModel.RadarPlaylist {
        HomeViewModel.RadarPlaylist(id: id, title: title, subtitle: nil, coverURL: nil)
    }

    // MARK: - Explore categories: aliases, merge, first-one-stands

    func testExploreCategoryAliasesFire() {
        let qqOptions = [
            QQMusicCatalogOption(id: 1, name: "国语"),
            QQMusicCatalogOption(id: 2, name: "华语"),
            QQMusicCatalogOption(id: 3, name: "官方歌单"),
        ]
        let categories = ExploreCategory.all(
            providers: [.netease, .qq, .kugou, .bodian, .qishui],
            qqCategories: qqOptions)

        let titles = categories.map(\.title)
        XCTAssertFalse(titles.contains("全部"), "全部 is per-platform, it does not merge")
        XCTAssertFalse(titles.contains("排行榜"), "排行榜 is the toplists shelf, not a category")
        XCTAssertFalse(titles.contains("国语"), "国语 normalizes to 华语")
        XCTAssertFalse(titles.contains("动漫"), "动漫 normalizes to ACG")
        XCTAssertFalse(titles.contains("电音"), "电音 normalizes to 电子")
        XCTAssertFalse(titles.contains("嘻哈"), "嘻哈 normalizes to 说唱")
        XCTAssertFalse(titles.contains("老歌"), "老歌 normalizes to 怀旧")
        XCTAssertFalse(titles.contains("官方歌单"), "官方歌单 normalizes to 官方")
        XCTAssertEqual(categories.first?.title, "推荐歌单")
        XCTAssertEqual(categories.dropFirst().first?.title, "精品歌单")
    }

    func testExploreCategoryRecommendedSources() {
        let categories = ExploreCategory.all(providers: [.netease, .qq, .kugou, .bodian, .qishui])
        let recommended = categories.first { $0.title == "推荐歌单" }
        let recommendedProviders = recommended?.sources.map(\.provider)
        XCTAssertEqual(recommendedProviders, [.netease, .qq, .bodian, .qishui],
                       "kugou has no 推荐歌单 (its categories are sort titles)")
        let highQuality = categories.first { $0.title == "精品歌单" }
        XCTAssertEqual(highQuality?.sources.map(\.provider), [.netease],
                       "精品歌单 is NetEase-only")
    }

    func testExploreCategoryFirstOneStandsAndDropIsRecorded() {
        let qqOptions = [
            QQMusicCatalogOption(id: 1, name: "国语"),
            QQMusicCatalogOption(id: 2, name: "华语"),
        ]
        let categories = ExploreCategory.all(providers: [.qq], qqCategories: qqOptions)
        let chinese = categories.first { $0.title == "华语" }
        XCTAssertEqual(chinese?.sources.count, 1, "one QQ feed under 华语")
        XCTAssertEqual(chinese?.sources.first?.feed, .qq(1), "the first name (国语) stands")
        XCTAssertEqual(chinese?.droppedNames, ["华语"], "the drop is recorded, not silent")
    }

    func testExploreCategoryBodianAliases() {
        let categories = ExploreCategory.all(providers: [.netease, .bodian])
        let acg = categories.first { $0.title == "ACG" }
        XCTAssertTrue(acg?.sources.contains { $0.provider == .bodian && $0.feed == .bodian(84) } ?? false,
                      "Bodian 动漫 (84) joins ACG")
        let electronic = categories.first { $0.title == "电子" }
        XCTAssertTrue(electronic?.sources.contains { $0.provider == .bodian && $0.feed == .bodian(122) } ?? false,
                      "Bodian 电音 (122) joins 电子")
        let rap = categories.first { $0.title == "说唱" }
        XCTAssertTrue(rap?.sources.contains { $0.provider == .bodian && $0.feed == .bodian(91) } ?? false,
                      "Bodian 嘻哈 (91) joins 说唱")
        let nostalgic = categories.first { $0.title == "怀旧" }
        XCTAssertTrue(nostalgic?.sources.contains { $0.provider == .bodian && $0.feed == .bodian(85) } ?? false,
                      "Bodian 老歌 (85) joins 怀旧")
    }

    // MARK: - Category model: round-robin mix

    func testCategoryMixRoundRobinAndDedup() throws {
        let a = AggregatePlaylistItem(provider: .netease, playlist: try makePlaylist(id: 1, name: "A"))
        let b = AggregatePlaylistItem(provider: .qq, playlist: try makePlaylist(id: 2, name: "B"))
        let c = AggregatePlaylistItem(provider: .netease, playlist: try makePlaylist(id: 3, name: "C"))
        let mixed = ExploreCategoryModel.mix([[a, c], [b]])
        XCTAssertEqual(mixed.map(\.id), [a.id, b.id, c.id],
                       "round-robin by index across the per-source lists")
        // Same numeric id on two platforms is two different playlists.
        let dup = AggregatePlaylistItem(provider: .qq, playlist: try makePlaylist(id: 1, name: "A-QQ"))
        let deduped = ExploreCategoryModel.mix([[a], [a, dup]])
        XCTAssertEqual(deduped.map(\.id), [a.id, dup.id])
    }

    // MARK: - Toplist interleave

    func testToplistInterleave() throws {
        let netease = try [makeToplist(id: 1, name: "飙升榜"), makeToplist(id: 2, name: "热歌榜")]
        let qq = try [makeToplist(id: 3, name: "巅峰榜")]
        let mixed = AggregateExploreModel.interleaveToplists([
            (provider: .netease, items: netease),
            (provider: .qq, items: qq),
        ])
        XCTAssertEqual(mixed.map { $0.toplist.id }, [1, 3, 2],
                       "round-robin by index across platforms")
        XCTAssertEqual(mixed.map(\.provider), [.netease, .qq, .netease])
    }

    // MARK: - Qishui scene cache

    func testQishuiSceneCacheRoundTripAndTTL() {
        let defaults = UserDefaults(suiteName: "Phase6Tests")!
        defaults.removePersistentDomain(forName: "Phase6Tests")
        defer { defaults.removePersistentDomain(forName: "Phase6Tests") }

        let scenes = [
            QishuiListeningScene(title: "熟悉模式", mode: "familiar", sceneID: nil),
            QishuiListeningScene(title: "新鲜模式", mode: "fresh", sceneID: nil),
        ]
        XCTAssertEqual(QishuiSceneCache.load(userID: "u1", defaults: defaults), [])
        XCTAssertFalse(QishuiSceneCache.isFresh(userID: "u1", defaults: defaults))

        let now = Date()
        QishuiSceneCache.save(scenes, userID: "u1", now: now, defaults: defaults)
        let loaded = QishuiSceneCache.load(userID: "u1", defaults: defaults)
        XCTAssertEqual(loaded, scenes)
        XCTAssertTrue(QishuiSceneCache.isFresh(userID: "u1", now: now, defaults: defaults))
        let stale = now.addingTimeInterval(QishuiSceneCache.ttl + 1)
        XCTAssertFalse(QishuiSceneCache.isFresh(userID: "u1", now: stale, defaults: defaults),
                       "older than the 900s TTL is stale")

        // Guests are never cached under an empty key.
        QishuiSceneCache.save(scenes, userID: nil, defaults: defaults)
        XCTAssertEqual(QishuiSceneCache.load(userID: nil, defaults: defaults), [])
        QishuiSceneCache.save(scenes, userID: "", defaults: defaults)
        XCTAssertEqual(QishuiSceneCache.load(userID: "", defaults: defaults), [])
    }

    // MARK: - Listening moods: no purple, stable lookup

    func testListeningMoodsHaveNoPurple() {
        // The banned stops, before the Phase 6 remap (see the mood file
        // header): any of these surviving is a regression.
        let banned: Set<UInt32> = [
            0x8F7BFF, 0x6A35D0, 0x8A2BFF, 0xFF4FD8,
            0x4A0A6B, 0x7A2BE0, 0x6A4FB0, 0x6A63FF,
        ]
        XCTAssertEqual(ListeningModeMood.all.count, 14)
        for mood in ListeningModeMood.all {
            XCTAssertEqual(mood.hexes.count, 4)
            for hex in mood.hexes {
                XCTAssertFalse(banned.contains(hex), "\(mood.id) still carries purple \(String(hex, radix: 16))")
            }
        }
    }

    func testListeningMoodLookup() {
        XCTAssertEqual(ListeningModeMood.mood(forModeName: "familiar"), .sweet)
        XCTAssertEqual(ListeningModeMood.mood(forModeName: "fresh"), .clear)
        XCTAssertEqual(ListeningModeMood.mood(forModeName: "default"), .easy)
        let unknown = ListeningModeMood.mood(forModeName: "some-new-mode")
        let unknownAgain = ListeningModeMood.mood(forModeName: "some-new-mode")
        XCTAssertEqual(unknown, unknownAgain, "unknown modes fall back deterministically")
        let calendar = Calendar.current
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5))!
        XCTAssertEqual(ListeningModeMood.mood(forDate: date), ListeningModeMood.mood(forDate: date))
    }

    // MARK: - Daily period: 6:00 boundary

    func testDailyPeriodBoundary() {
        let calendar = Calendar.current
        var components = calendar.dateComponents([.year, .month, .day], from: Date())
        components.hour = 5
        components.minute = 59
        let beforeSix = calendar.date(from: components)!
        let yesterday = calendar.date(byAdding: .day, value: -1, to: beforeSix)!
        let yesterdayParts = calendar.dateComponents([.year, .month, .day], from: yesterday)
        let expectedBefore = "\(yesterdayParts.year!)-\(yesterdayParts.month!)-\(yesterdayParts.day!)"
        XCTAssertEqual(AggregateProviderHome.dailyPeriod(now: beforeSix), expectedBefore,
                       "before 6:00 the daily still belongs to yesterday")

        components.hour = 6
        components.minute = 0
        let atSix = calendar.date(from: components)!
        let todayParts = calendar.dateComponents([.year, .month, .day], from: atSix)
        let expectedAt = "\(todayParts.year!)-\(todayParts.month!)-\(todayParts.day!)"
        XCTAssertEqual(AggregateProviderHome.dailyPeriod(now: atSix), expectedAt)
    }

    // MARK: - Song / playlist shelves: repeats rule

    func testSongShelvesDropDailyAndSuggestionRepeats() {
        let t1 = makeTrack(id: 1)
        let t2 = makeTrack(id: 2)
        let t3 = makeTrack(id: 3)
        let contents: [HomeDiscoverySlot: HomeDiscoveryContent] = [
            .trending: .songs([t1, t2, t3]),
        ]
        let shelves = AggregateProviderHome.songShelves(
            from: contents, excludingDaily: [t1.id], excludingSuggestions: [t2.id])
        XCTAssertEqual(shelves.count, 1)
        XCTAssertEqual(shelves.first?.tracks.map(\.id), [t3.id],
                       "a song keeps its earliest placement (daily / suggestions first)")
    }

    func testPlaylistShelvesDropFeatured() throws {
        let p1 = try makePlaylist(id: 1, name: " featured ")
        let p2 = try makePlaylist(id: 2, name: "other")
        let contents: [HomeDiscoverySlot: HomeDiscoveryContent] = [
            .playlists: .playlists([p1, p2]),
        ]
        let shelves = AggregateProviderHome.playlistShelves(from: contents, excludingFeatured: [p1.id])
        XCTAssertEqual(shelves.first?.playlists.map(\.id), [p2.id],
                       "featured playlists already sit in the featured row")
    }

    // MARK: - Featured row: interleave + placeholders

    func testFeatureSlotsPlaceholdersBeforeFirstLoad() {
        let homes = [
            AggregateProviderHome(provider: .netease, userID: "1"),
            AggregateProviderHome(provider: .qq, userID: "2"),
        ]
        let slots = AggregateHomeModel.featureSlots(for: homes)
        XCTAssertEqual(slots.count, 5, "five placeholders keep the row's height stable")
        XCTAssertTrue(slots.allSatisfy(\.isPlaceholder))
        XCTAssertTrue(slots[0].isMix, "the first placeholder reserves the daily mix slot")
        XCTAssertFalse(slots[1].isMix)
    }

    func testFeatureSlotsInterleaveAcrossPlatforms() {
        let netease = AggregateProviderHome(provider: .netease, userID: "1")
        netease.daily = [makeTrack(id: 1), makeTrack(id: 2)]
        netease.radars = [makeRadar(id: 10, title: "私人雷达")]
        netease.didLoad = true

        let qq = AggregateProviderHome(provider: .qq, userID: "2")
        qq.daily = [makeTrack(id: 3)]
        qq.didLoad = true

        let qishui = AggregateProviderHome(provider: .qishui, userID: "3")
        qishui.scenes = [QishuiListeningScene(title: "熟悉模式", mode: "familiar", sceneID: nil)]
        qishui.didLoad = true

        let kugou = AggregateProviderHome(provider: .kugou, userID: "4")
        kugou.didLoad = true

        let slots = AggregateHomeModel.featureSlots(for: [netease, qq, qishui, kugou])
        XCTAssertFalse(slots.contains(where: \.isPlaceholder))
        // Round-robin by index: every platform's first card lands in
        // the first three positions.
        let firstThree = Array(slots.prefix(3)).map(\.provider)
        XCTAssertEqual(Set(firstThree), [.netease, .qq, .qishui])
        XCTAssertEqual(slots.count, 6, "netease daily+FM+radar, qq daily+FM, qishui scene")
        XCTAssertEqual(slots.filter(\.isCover).count, 1, "only the radar cover; under the cap of 4")
        XCTAssertEqual(slots.last?.kind, .radar)
    }
}
