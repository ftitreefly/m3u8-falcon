//
//  PlaylistInspection.swift
//  M3U8Falcon
//
//  Helpers for telling master and media playlists apart and for choosing
//  a variant stream from a master playlist.
//

import Foundation

public extension M3U8Parser {
    /// Detects whether playlist text is a master or a media playlist.
    ///
    /// A playlist is a master playlist when it declares variant streams
    /// (`#EXT-X-STREAM-INF`); otherwise it is treated as a media playlist.
    ///
    /// - Parameter content: Raw playlist text (any line endings)
    /// - Returns: `.master` or `.media`
    static func detectPlaylistType(_ content: String) -> PlaylistType {
        let isMaster = normalizedLines(content).contains { $0.hasPrefix(EXT_X_STREAM_INF.tag) }
        return isMaster ? .master : .media
    }
}

public extension EXT_X_STREAM_INF {
    /// Number of pixels described by `RESOLUTION` (e.g. `1280x720` → 921 600), or 0 when absent.
    var pixelCount: Int {
        let parts = resolution.lowercased().split(separator: "x")
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else {
            return 0
        }
        return width * height
    }

    /// Short human-readable description, e.g. `1280x720 @ 2.50 Mbps`.
    var summary: String {
        let rate = bandwidth > 0 ? String(format: "%.2f Mbps", Double(bandwidth) / 1_000_000) : "unknown bitrate"
        return resolution.isEmpty ? rate : "\(resolution) @ \(rate)"
    }
}

public extension MasterPlaylist {
    /// Picks the variant stream matching the requested quality.
    ///
    /// Variants are ranked by `BANDWIDTH`, then by resolution. `.highest`, `.auto`
    /// and `.custom` pick the top-ranked variant (no network-adaptive or custom
    /// criteria are available for offline downloads); `.lowest` picks the bottom one.
    ///
    /// - Parameter quality: The desired quality
    /// - Returns: The selected variant, or `nil` if the playlist has no variants
    func preferredVariant(for quality: DownloadQuality) -> EXT_X_STREAM_INF? {
        let ranked = tags.streamTags.sorted {
            ($0.bandwidth, $0.pixelCount) < ($1.bandwidth, $1.pixelCount)
        }
        switch quality {
        case .lowest:
            return ranked.first
        case .highest, .auto, .custom:
            return ranked.last
        }
    }

    /// Absolute URL of a variant's media playlist.
    func url(for variant: EXT_X_STREAM_INF) -> URL? {
        let uri = variant.uri.trimmingCharacters(in: .whitespaces)
        guard !uri.isEmpty else { return nil }
        let candidate = URL(string: uri, relativeTo: baseUrl)
            ?? uri.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
                .flatMap { URL(string: $0, relativeTo: baseUrl) }
        guard let resolved = candidate?.absoluteURL, resolved.scheme != nil else { return nil }
        return resolved
    }

    /// Alternative audio renditions (with their own playlist URI) referenced by a variant.
    ///
    /// When non-empty, the variant's own playlist usually carries video only and the
    /// audio lives in these separate playlists.
    func separateAudioRenditions(for variant: EXT_X_STREAM_INF) -> [EXT_X_MEDIA] {
        guard let group = variant.audio, !group.isEmpty else { return [] }
        return tags.mediaTags.filter {
            $0.mediaType == .audio && $0.groupId == group && !$0.uri.isEmpty
        }
    }

    /// Default (or first) separate audio rendition that should be downloaded with `variant`.
    func preferredAudioRendition(for variant: EXT_X_STREAM_INF) -> EXT_X_MEDIA? {
        let renditions = separateAudioRenditions(for: variant)
        return renditions.first { $0.attributes["DEFAULT"]?.uppercased() == "YES" } ?? renditions.first
    }
}
