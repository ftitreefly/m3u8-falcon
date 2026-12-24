//
//  MediaSegmentLayout.swift
//  M3U8Falcon
//
//  Per-segment download layout derived from a media playlist:
//  URI, optional EXT-X-BYTERANGE, and the EXT-X-MAP initialization section
//  that applies to that segment.
//

import Foundation

/// Byte range of a media resource (`length[@offset]`).
struct MediaByteRange: Sendable, Equatable {
    let length: Int
    /// Explicit offset, or `nil` when the range continues from the previous
    /// sub-range of the same resource (RFC 8216 §4.3.2.2).
    let offset: Int?

    static func parse(_ value: String) -> MediaByteRange? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let length = Int(parts[0]), length > 0 else { return nil }
        if parts.count == 2 {
            guard let offset = Int(parts[1]), offset >= 0 else { return nil }
            return MediaByteRange(length: length, offset: offset)
        }
        return MediaByteRange(length: length, offset: nil)
    }

    func resolvedOffset(previousEnd: Int?) -> Int {
        offset ?? previousEnd ?? 0
    }
}

/// Initialization section referenced by `#EXT-X-MAP`.
struct MediaInitializationSection: Sendable, Equatable {
    let uri: String
    let byteRange: MediaByteRange?
}

/// One media segment as it appears in the playlist.
struct LaidOutSegment: Sendable, Equatable {
    let uri: String
    let byteRange: MediaByteRange?
    let initialization: MediaInitializationSection?
}

enum MediaSegmentLayout {
    /// Walks a media playlist and returns one layout entry per `#EXTINF` segment,
    /// resolving implicit BYTERANGE offsets against the previous sub-range of the same URI.
    static func parse(_ content: String) -> [LaidOutSegment] {
        let lines = M3U8Parser.normalizedLines(content)
        var segments: [LaidOutSegment] = []
        var currentMap: MediaInitializationSection?
        var pendingRange: MediaByteRange?
        var nextOffsetByURI: [String: Int] = [:]
        var index = 0

        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix(EXT_X_MAP.tag) {
                if let parsed = parseMap(line) {
                    let resolvedMapRange = resolve(parsed.byteRange, uri: parsed.uri, nextOffsetByURI: &nextOffsetByURI)
                    currentMap = MediaInitializationSection(uri: parsed.uri, byteRange: resolvedMapRange)
                } else {
                    currentMap = nil
                }
                index += 1
                continue
            }
            if line.hasPrefix(EXT_X_BYTERANGE.tag) {
                pendingRange = MediaByteRange.parse(String(line.dropFirst(EXT_X_BYTERANGE.tag.count)))
                index += 1
                continue
            }
            if line.hasPrefix(EXTINF.tag) {
                guard index + 1 < lines.count,
                      !lines[index + 1].hasPrefix("#"),
                      (try? TagCreation.createTag(EXTINF.self, text: "\(line)\n\(lines[index + 1])")) != nil else {
                    index += (index + 1 < lines.count && !lines[index + 1].hasPrefix("#")) ? 2 : 1
                    pendingRange = nil
                    continue
                }
                let uri = lines[index + 1]
                let resolvedRange = resolve(pendingRange, uri: uri, nextOffsetByURI: &nextOffsetByURI)
                segments.append(LaidOutSegment(uri: uri, byteRange: resolvedRange, initialization: currentMap))
                pendingRange = nil
                index += 2
                continue
            }
            index += 1
        }
        return segments
    }

    private static func parseMap(_ line: String) -> MediaInitializationSection? {
        let attributes = EXT_X_MAP.getAttributes(
            from: String(line.dropFirst(EXT_X_MAP.tag.count)),
            seperatedBy: ",",
            extrasToRemove: ["\""]
        )
        guard let uri = attributes["URI"], !uri.isEmpty else { return nil }
        let range = attributes["BYTERANGE"].flatMap(MediaByteRange.parse)
        return MediaInitializationSection(uri: uri, byteRange: range)
    }

    private static func resolve(
        _ range: MediaByteRange?, uri: String, nextOffsetByURI: inout [String: Int]
    ) -> MediaByteRange? {
        guard let range else { return nil }
        let offset = range.resolvedOffset(previousEnd: nextOffsetByURI[uri])
        nextOffsetByURI[uri] = offset + range.length
        return MediaByteRange(length: range.length, offset: offset)
    }
}
