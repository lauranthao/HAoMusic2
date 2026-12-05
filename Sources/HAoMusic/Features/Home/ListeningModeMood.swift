// ListeningModeMood.swift — the 14 listening-mood groups used by the
// aggregate home's featured mix cards.
//
// (Phase 6, N3: the mood groups are data, ported as data from Coda's
// ListeningModeMood — the names and the 4-stop structure, not its code.
// Every purple stop is remapped: chen's rule is no purple anywhere in
// the UI. The remaps: Night 0x8F7BFF -> 0x5F8FFF, 0x6A35D0 -> 0x2B4CB8;
// Electric 0x8A2BFF -> 0x2B6BFF, 0xFF4FD8 -> 0xFF5F7A, 0x2A0A7A -> 0x0A1A5E;
// Nightlife 0x4A0A6B -> 0x5E0A2E, 0x7A2BE0 -> 0xD6336C; Sorrow 0x6A4FB0 ->
// 0x4F6FB0; On the way 0x6A63FF -> 0x3D7BFF. The test file asserts none of
// the banned hexes survive. Icons are SF Symbols already used elsewhere
// in this repo — no guessed symbol names.)
import SwiftUI

struct ListeningModeMood: Hashable {
    let id: String
    /// Four stops: light, lightest, deep, accent. The flowing artwork
    /// draws one blurred ellipse per stop.
    let hexes: [UInt32]
    /// SF Symbol, verified in-repo (see the file header).
    let icon: String

    var colors: [Color] { hexes.map { Color(hex: $0) } }

    /// The mood for a Qishui listening mode name ("familiar", "fresh",
    /// "default", ...). Unknown names fall back to a deterministic pick
    /// from the name's hash, so the same mode always gets the same mood.
    static func mood(forModeName name: String) -> ListeningModeMood {
        switch name {
        case "familiar": return sweet
        case "fresh": return clear
        case "default": return easy
        default:
            // Remainder first, then abs: abs(hashValue) would trap on
            // Int.min, the remainder is already bounded by the count.
            let index = abs(name.hashValue % all.count)
            return all[index]
        }
    }

    /// The mood for a day: rotates through the groups so the daily card
    /// feels fresh without ever repeating two days in a row.
    static func mood(forDate date: Date = Date()) -> ListeningModeMood {
        let day = Calendar.current.ordinality(of: .day, in: .era, for: date) ?? 0
        return all[day % all.count]
    }

    static let easy = ListeningModeMood(
        id: "easy",
        hexes: [0x18A83A, 0x9AD03A, 0x0B5A2C, 0x22B3A0],
        icon: "heart.fill")
    static let clear = ListeningModeMood(
        id: "clear",
        hexes: [0x00B596, 0x7FE8C8, 0x045E5C, 0x2FB9DE],
        icon: "sparkles")
    static let water = ListeningModeMood(
        id: "water",
        hexes: [0x0A8BFF, 0x5FD6FF, 0x00409E, 0x1FC9C0],
        icon: "waveform")
    static let way = ListeningModeMood(
        id: "way",
        hexes: [0x2B6BFF, 0x85B8FF, 0x0B2A94, 0x3D7BFF],
        icon: "headphones")
    static let night = ListeningModeMood(
        id: "night",
        hexes: [0x3B3FD8, 0x5F8FFF, 0x140F5E, 0x2B4CB8],
        icon: "star.fill")
    static let focus = ListeningModeMood(
        id: "focus",
        hexes: [0x12799C, 0x55C2D6, 0x07324F, 0x2A5FB8],
        icon: "clock.fill")
    static let sorrow = ListeningModeMood(
        id: "sorrow",
        hexes: [0x3A5FC0, 0x8FA3E8, 0x14204F, 0x4F6FB0],
        icon: "music.note")
    static let electric = ListeningModeMood(
        id: "electric",
        hexes: [0x2B6BFF, 0xFF5F7A, 0x0A1A5E, 0x2296FF],
        icon: "bolt.fill")
    static let nightlife = ListeningModeMood(
        id: "nightlife",
        hexes: [0xC81F9E, 0xFF7AB8, 0x5E0A2E, 0xD6336C],
        icon: "mic.fill")
    static let sweet = ListeningModeMood(
        id: "sweet",
        hexes: [0xFF3F7F, 0xFF9EB8, 0xA0104F, 0xFF6F61],
        icon: "wand.and.stars")
    static let energy = ListeningModeMood(
        id: "energy",
        hexes: [0xFF3B1F, 0xFF9A3D, 0x9A0A14, 0xF0386B],
        icon: "speaker.wave.2.fill")
    static let joy = ListeningModeMood(
        id: "joy",
        hexes: [0xFF8A00, 0xFFCB3A, 0xB83A00, 0xFF5F3A],
        icon: "music.quarternote.3")
    static let memories = ListeningModeMood(
        id: "memories",
        hexes: [0xC8662B, 0xF2B26A, 0x66280F, 0xB8452F],
        icon: "calendar")
    static let vermilion = ListeningModeMood(
        id: "vermilion",
        hexes: [0xD6283A, 0xF2A65A, 0x6E0F1E, 0xC8502B],
        icon: "star.fill")

    static let all: [ListeningModeMood] = [
        easy, clear, water, way, night, focus, sorrow, electric,
        nightlife, sweet, energy, joy, memories, vermilion,
    ]
}

private extension Color {
    /// 0xRRGGBB, opaque.
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}
