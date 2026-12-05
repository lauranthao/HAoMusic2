import Foundation

/// What a search hit is, independent of the platform that lists it.
///
/// Strict on purpose: a duplicate row is a smaller mistake than hiding a
/// different recording, album or artist behind the wrong one. Two hits
/// merge only when every field that names the recording agrees — the
/// same title, the same edition, the same main artist both ways, the
/// same album, and a duration within a few seconds. Anything less splits:
/// a Live cut, an accompaniment track, a cover, or a look-alike singer
/// stays its own row.
///
/// This is HAo's own implementation of the rules in the port plan
/// (Phase 3, N4): the normalizers, the title parser and the shinjitai
/// table below are written here, for HAo's models. Nothing in this file
/// is copied from the reference app.
struct SearchIdentity {
    private enum Kind { case song, album, artist }

    private let kind: Kind
    /// Normalized title; empty for artists.
    private let base: String
    /// Recognised recordings (Live, 伴奏, Remix …) and other named editions.
    private let editions: Set<String>
    /// Every spelling of each credited artist, the main artist first.
    private let artists: [Set<String>]
    private let durationMS: Int
    private let trackCount: Int
    /// The song's normalized album title; empty for albums and artists.
    private let album: String

    /// Songs need their album: catalogs list karaoke tracks, uploads and
    /// look-alikes under the very title, singer and length, but without
    /// the album, so a song without one never stands for another
    /// platform's.
    static func song(_ track: Track) -> SearchIdentity? {
        let album = albumKey(track.album.name)
        guard !album.isEmpty else { return nil }
        return make(.song, title: track.name, artists: track.artists.map(\.name),
                    durationMS: track.durationMS, album: album)
    }

    /// "叶惠美" and "葉惠美 (Deluxe)" are one album to a song on it: the
    /// album key is the title with its edition brackets stripped.
    private static func albumKey(_ name: String) -> String {
        let parsed = SearchTitle(name)
        return parsed.base.isEmpty ? SearchText.normalized(name) : parsed.base
    }

    static func album(_ album: AlbumSummary) -> SearchIdentity? {
        Self.album(named: album.name, artist: album.artistName, trackCount: album.size)
    }

    static func album(named name: String, artist: String, trackCount: Int) -> SearchIdentity? {
        make(.album, title: name, artists: [artist], trackCount: trackCount)
    }

    static func artist(_ artist: ArtistSummary) -> SearchIdentity? {
        // Every platform has its own "周杰伦." and "周杰伦♚"; they are
        // not one person, so a decorated name never gets an identity.
        guard !SearchText.isDecorated(artist.name) else { return nil }
        let spellings = SearchText.spellings(of: artist.name)
        return spellings.isEmpty
            ? nil
            : SearchIdentity(kind: .artist, base: "", editions: [], artists: [spellings],
                             durationMS: 0, trackCount: 0, album: "")
    }

    private static func make(_ kind: Kind, title: String, artists: [String],
                             durationMS: Int = 0, trackCount: Int = 0, album: String = "") -> SearchIdentity? {
        let parsed = SearchTitle(title)
        let base = parsed.base.isEmpty ? SearchText.normalized(title) : parsed.base
        let credited = artists.flatMap(credits).map(SearchText.spellings).filter { !$0.isEmpty }
        guard !base.isEmpty, !credited.isEmpty else { return nil }
        let named = parsed.annotations.filter { isEdition($0) && !plainEditions.contains($0) }
        return SearchIdentity(kind: kind, base: base, editions: parsed.versions.union(named),
                              artists: credited, durationMS: durationMS, trackCount: trackCount, album: album)
    }

    /// Two hits can only be the same when they share one of these:
    /// the normalized title for songs and albums, the main artist's
    /// spellings for artists.
    var buckets: Set<String> { kind == .artist ? artists[0] : [base] }

    func matches(_ other: SearchIdentity) -> Bool {
        guard kind == other.kind, base == other.base, editions == other.editions else { return false }
        switch kind {
        case .artist: return !artists[0].isDisjoint(with: other.artists[0])
        case .song: return album == other.album && sharesMainArtist(with: other) && sameLength(as: other)
        case .album: return sharesMainArtist(with: other) && sameSize(as: other)
        }
    }

    /// Each side's main artist must be credited by the other: a cover
    /// that lists the original singer second is still a cover.
    private func sharesMainArtist(with other: SearchIdentity) -> Bool {
        other.artists.contains { !$0.isDisjoint(with: artists[0]) }
            && artists.contains { !$0.isDisjoint(with: other.artists[0]) }
    }

    /// Length is a recording discriminator, so an unknown length blocks
    /// a match instead of guessing: two recordings that share a title,
    /// artist and album but report no length stay separate. Concert
    /// repeats of a song land at almost the same length, so Live cuts
    /// get a tighter 1s window than the 3s studio window.
    private func sameLength(as other: SearchIdentity) -> Bool {
        guard durationMS > 0, other.durationMS > 0 else { return false }
        return abs(durationMS - other.durationMS) <= (editions.contains("live") ? 1_000 : 3_000)
    }

    /// Album sizes are the opposite: platforms miss a few tracks of the
    /// same album, and the count is often absent, so an unknown size
    /// does not block a match. A single is still not its album: when
    /// both sizes are known and differ by more than two, the smaller
    /// must hold at least 70% of the larger.
    private func sameSize(as other: SearchIdentity) -> Bool {
        guard trackCount > 0, other.trackCount > 0 else { return true }
        let (small, large) = (min(trackCount, other.trackCount), max(trackCount, other.trackCount))
        return large - small <= 2 ? (small > 1 || large == 1) : Double(small) >= Double(large) * 0.7
    }

    /// Split one credited-artist string into its artists. A band name
    /// may itself contain "&" or "/", so the whole string is kept as
    /// one credit alongside the split parts.
    private static func credits(_ text: String) -> [String] {
        let parts = SearchText.splitArtists(text)
        return parts.count > 1 ? parts + [text] : parts
    }

    /// An annotation names an edition (and so a different recording)
    /// when it carries a version word, a part number, or a series
    /// marker. Remaster and similar labels are absent on purpose: the
    /// recording stays the same.
    private static func isEdition(_ annotation: String) -> Bool {
        annotation.range(of: #"(版|本|ver|version|mix|remaster(ed)?|deluxe|edition)$|^(part|pt|vol|disc)?\d+$|^第.+[集章部季辑期]"#,
                         options: .regularExpression) != nil
    }

    /// Editions that do not name a different recording: the plain
    /// release of the same album or song. These never split an identity.
    private static let plainEditions: Set<String> = [
        "原版", "正式版", "完整版", "专辑版", "albumversion", "originalversion",
    ]
}

// MARK: - Text normalization

/// The string scrubbing behind identity: Traditional → Simplified, then
/// case / diacritic / width folding, then letters and numbers only.
/// Two spellings that differ only in script, case or punctuation fold
/// to the same key.
enum SearchText {
    static func normalized(_ text: String) -> String {
        let simplified = text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
        return simplified.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    static func splitArtists(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "/、,，;&＆"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Every spelling one artist name answers to. "Taylor Swift
    /// (泰勒·斯威夫特)" answers to both names: the text outside the
    /// brackets, the text inside them, and the whole name, each folded
    /// through the shinjitai map. A decorated name answers only to
    /// itself, so it can only ever match its own exact spelling.
    static func spellings(of name: String) -> Set<String> {
        if isDecorated(name) { return [name.trimmingCharacters(in: .whitespaces).lowercased()] }
        var outside = "", inside = ""
        var depth = 0
        for character in name {
            if "(（[".contains(character) { depth += 1 }
            else if ")）]".contains(character) { depth = max(0, depth - 1) }
            else if depth > 0 { inside.append(character) }
            else { outside.append(character) }
        }
        return Set([name, outside, inside].map(key)).subtracting([""])
    }

    /// The folded key for one artist spelling: normalized, then
    /// Japanese shinjitai replaced by their Chinese forms.
    static func key(_ name: String) -> String {
        String(normalized(name).map { shinjitai[$0] ?? $0 })
    }

    /// A look-alike of another name: a symbol in it, or punctuation
    /// after Chinese text at the end ("周杰伦." / "周杰伦♚").
    static func isDecorated(_ name: String) -> Bool {
        name.range(of: #"\p{So}|[\p{Han}][.。·,，'~_\-]+\s*$"#, options: .regularExpression) != nil
    }

    /// Japanese shinjitai ("久石譲" on NetEase, "久石让" on QQ) is not
    /// traditional Chinese, so the Traditional-Simplified transform
    /// leaves it alone — this table folds it by hand.
    private static let shinjitai: [Character: Character] = [
        "譲": "让", "沢": "泽", "浜": "滨", "広": "广", "歩": "步", "竜": "龙", "桜": "樱",
        "恵": "惠", "斎": "斋", "斉": "齐", "辺": "边", "邉": "边", "渕": "渊", "栄": "荣",
        "亜": "亚", "円": "圆", "駅": "驿", "嶋": "岛", "嶌": "岛", "徳": "德", "瀬": "濑",
        "滝": "泷", "鉄": "铁", "塚": "冢", "剣": "剑", "薫": "薰", "黒": "黑", "涼": "凉",
        "霊": "灵", "聡": "聪", "伝": "传", "継": "继", "続": "续", "対": "对", "単": "单",
        "戦": "战", "鶴": "鹤", "亀": "龟", "髙": "高", "﨑": "崎", "実": "实", "穂": "穗",
        "県": "县", "険": "险", "検": "检", "験": "验", "楽": "乐", "気": "气", "帰": "归",
        "団": "团", "様": "样", "経": "经", "総": "总", "読": "读", "顕": "显", "芸": "艺",
    ]
}

// MARK: - Title parsing

/// A song or album title as catalogs write it, split into what names
/// the song, what names the recording, and what merely annotates it.
///
/// "River Flows in You (你的心河)", "Summer (映画「菊次郎の夏」より)"
/// and "晴天 - 电影《X》插曲" name the same recordings as their bare
/// titles, while "晴天 (Live)" or "晴天 (伴奏)" do not. Only recognised
/// version tags take part in identity; every other bracket or dash
/// suffix is an annotation.
struct SearchTitle: Equatable {
    /// Normalized title with brackets, dash suffixes and featured artists removed.
    let base: String
    /// Canonical recording tags such as "live", "inst", "remix".
    let versions: Set<String>
    /// Normalized annotation segments: translations, sources, featured artists.
    let annotations: [String]

    init(_ raw: String) {
        var outside = ""
        var segments: [String] = []
        var depth = 0
        var current = ""
        for character in raw {
            if Self.openers.contains(character) {
                if depth == 0 { current = "" } else { current.append(character) }
                depth += 1
            } else if Self.closers.contains(character), depth > 0 {
                depth -= 1
                if depth == 0 { segments.append(current) } else { current.append(character) }
            } else if depth > 0 {
                current.append(character)
            } else {
                outside.append(character)
            }
        }
        if depth > 0 { outside += current }
        // "Title - Live", "Title – 电影《X》插曲": a spaced dash starts a suffix.
        if let dash = outside.range(of: #"\s+[-–—－]\s+"#, options: .regularExpression) {
            segments.append(String(outside[dash.upperBound...]))
            outside = String(outside[..<dash.lowerBound])
        }
        if let feat = outside.range(of: #"\s+(feat\.?|ft\.?|featuring)\s+"#,
                                     options: [.regularExpression, .caseInsensitive]) {
            segments.append(String(outside[feat.lowerBound...]))
            outside = String(outside[..<feat.lowerBound])
        }
        base = SearchText.normalized(outside)
        var versions = Set<String>()
        var annotations: [String] = []
        for segment in segments {
            let tags = Self.versionTags(in: segment)
            if tags.isEmpty {
                let key = SearchText.normalized(segment)
                if !key.isEmpty { annotations.append(key) }
            } else {
                versions.formUnion(tags)
            }
        }
        self.versions = versions
        self.annotations = annotations
    }

    private static let openers: Set<Character> = ["(", "（", "[", "《", "〈", "〔"]
    private static let closers: Set<Character> = [")", "）", "]", "》", "〉", "〕"]

    /// Tags that name a different recording or arrangement. Remaster
    /// and similar labels are absent on purpose: the recording stays
    /// the same.
    private static let tagPatterns: [(tag: String, pattern: String)] = [
        ("live", #"\blive\b|现场|現場|演唱会|演唱會|音乐会|ライブ"#),
        ("inst", #"伴奏|\binst\b|\binst\.|instrumental|karaoke|off\s*vocal|オフボーカル|纯音乐版|純音樂版|消音"#),
        ("remix", #"remix|\brmx\b|\bmix\b"#),
        ("dj", #"\bdj\b|dj版|慢摇|慢搖"#),
        ("acoustic", #"acoustic|不插电|不插電|unplugged"#),
        ("piano", #"钢琴|鋼琴|piano"#),
        ("guitar", #"吉他|guitar"#),
        ("orchestra", #"交响|交響|orchestra|symphon"#),
        ("female", #"女声|女聲|女生版|female"#),
        ("male", #"男声|男聲|男生版|(?<!fe)\bmale\b"#),
        ("chorus", #"合唱版|对唱版|對唱版|duet"#),
        ("demo", #"\bdemo\b|小样|小樣"#),
        ("cover", #"\bcover\b|翻唱|翻自"#),
        ("speed", #"加速|降速|减速|慢速|倍速|sped\s*up|slowed|nightcore|\d(\.\d+)?\s*x\b"#),
        ("extended", #"extended|加长|加長"#),
        ("edit", #"radio\s*edit|\bedit\b|剪辑版|剪輯版"#),
        ("short", #"tv\s*size|tv版|short\s*ver|片段"#),
        ("lang:yue", #"粤语|粵語"#),
        ("lang:zh", #"国语|國語|普通话|普通話"#),
        ("lang:ja", #"日语版|日語版|日文版|japanese\s*ver"#),
        ("lang:en", #"英文版|英语版|英語版|english\s*ver"#),
        ("lang:ko", #"韩语版|韓語版|韩文版|korean\s*ver"#),
    ]

    static func versionTags(in segment: String) -> Set<String> {
        let text = segment.lowercased()
        return Set(tagPatterns.compactMap { item in
            text.range(of: item.pattern, options: .regularExpression) == nil ? nil : item.tag
        })
    }
}
