import SwiftUI

/// Links the current track metadata to its artist and album without requiring
/// the immersive presentation to own a second navigation stack.
struct NowPlayingTrackDestinationLinks: View {
    let track: Track
    let font: Font
    let color: Color
    let onOpenDestination: (Destination) -> Void

    private var artists: [ArtistRef] {
        track.artists.filter { $0.id != 0 && !$0.name.isEmpty }
    }

    private var hasAlbumLink: Bool {
        track.album.id != 0 && !track.album.name.isEmpty
    }

    var body: some View {
        Group {
        // No artist text and no album to link to: hide the line entirely
        // instead of rendering an empty Text under the title.
        if artists.isEmpty && track.artistNames.isEmpty && !hasAlbumLink {
            EmptyView()
        } else {
            HStack(spacing: 0) {
                if artists.isEmpty {
                    if !track.artistNames.isEmpty {
                        Text(track.artistNames)
                    }
                } else {
                    ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                        if index > 0 {
                            Text(" / ")
                        }
                        Button {
                            onOpenDestination(.artist(artist.id, nil))
                        } label: {
                            Text(artist.name)
                                .contentShape(Rectangle())
                                .padding(.vertical, Theme.Spacing.tight)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开歌手：\(artist.name)")
                    }
                }

            if hasAlbumLink {
                if !track.artistNames.isEmpty {
                    Text(" — ")
                }
                Button {
                    onOpenDestination(.album(track.album.id, nil))
                } label: {
                    Text(track.album.name)
                        .contentShape(Rectangle())
                        .padding(.vertical, Theme.Spacing.tight)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开专辑：\(track.album.name)")
            }
        }
        }
        }
        .font(font)
        .foregroundStyle(color)
        .lineLimit(1)
        .accessibilityElement(children: .contain)
    }
}
