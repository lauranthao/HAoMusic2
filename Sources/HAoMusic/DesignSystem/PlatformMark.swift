import SwiftUI

/// One shared platform mark (Phase 10, I4): the platform's short name in a
/// single color that follows the surrounding text. No glyph paths, no
/// per-platform colors, no accent capsule — every provenance mark in the
/// app renders through here, so the marks stay one design in light and
/// dark mode alike.
///
/// Row trailing marks (`TrackRow`'s `trailingText`) and subtitle provenance
/// strings stay as text — they share their slot with non-mark text — but
/// they already render as single-color secondary/tertiary text, the same
/// idea in a smaller slot.
struct PlatformMark: View {
    let provider: MusicProvider

    var body: some View {
        Text(provider.shortName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

extension PlatformMark {
    /// Corner mark on a cover: the same short name in white, top-leading,
    /// sized to the cover (`side * 0.045`, 9pt floor) over a dark scrim
    /// capsule so it reads on any artwork. One rule for the explore
    /// toplist cards and the Cover Flow cards alike.
    struct OnCover: View {
        let providers: [MusicProvider]
        var side: CGFloat = 200

        var body: some View {
            if !providers.isEmpty {
                HStack(spacing: 4) {
                    ForEach(providers, id: \.self) { provider in
                        Text(provider.shortName)
                            .font(.system(size: max(9, side * 0.045), weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.45), in: Capsule())
                    }
                }
                .padding(6)
            }
        }
    }
}
