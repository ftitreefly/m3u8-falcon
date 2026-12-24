//
//  Tags.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/7/13.
//
//  Some code in this file is referenced or adapted from go-swifty-m3u8 (https://github.com/gal-orlanczyk/go-swifty-m3u8)
//  Copyright (c) Gal Orlanczyk
//  Licensed under the MIT License.
//
//  The MIT License (MIT)
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.
//

import Foundation

// swiftlint:disable all

/// Repesents `EXTM3U` tag.
public class EXTM3U: BaseTag, @unchecked Sendable {
    override public class var tag: String { return "#EXTM3U" }
}

/// Repesents `EXT-X-INDEPENDENT-SEGMENTS` tag.
public class EXT_X_INDEPENDENT_SEGMENTS: BaseTag, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-INDEPENDENT-SEGMENTS" }
}

/// Repesents `EXT-X-TARGETDURATION` tag.
public class EXT_X_TARGETDURATION: BaseValueTag<Int>, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-TARGETDURATION:" }
}

/// Repesents `EXT-X-VERSION` tag.
public class EXT_X_VERSION: BaseValueTag<Int>, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-VERSION:" }
}

/// Repesents `EXT-X-MEDIA-SEQUENCE` tag.
public class EXT_X_MEDIA_SEQUENCE: BaseValueTag<Int>, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-MEDIA-SEQUENCE:" }
}

/// Repesents a type with vod/event options.
public enum PlaylistTagType: String, StringInitializable, Sendable {
    
    case vod = "VOD", event = "EVENT"
    
    public init?(_ string: String) {
        self.init(rawValue: string)
    }
}

/// Repesents `EXT-X-PLAYLIST-TYPE` tag.
public class EXT_X_PLAYLIST_TYPE: BaseValueTag<PlaylistTagType>, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-PLAYLIST-TYPE:" }
}

/// Repesents a type with yes/no options.
public enum BoolTagType: String, StringInitializable, Sendable {
    case yes = "YES", no = "NO"
    
    public init?(_ string: String) {
        self.init(rawValue: string)
    }
}

/// Repesents `EXT-X-ALLOW-CACHE` tag.
public class EXT_X_ALLOW_CACHE: BaseValueTag<BoolTagType>, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-ALLOW-CACHE:" }
}

/// Repesents `EXT-X-BITRATE` tag.
public class EXT_X_BITRATE: BaseValueTag<Int>, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-BITRATE:" }
}

/// Repesents `EXT-X-ENDLIST` tag.
public class EXT_X_ENDLIST: BaseTag, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-ENDLIST" }
}

/// Repesents `EXTINF` tag.
public class EXTINF: BaseValueTag<Double>, MultilineTag, @unchecked Sendable {
    override public class var tag: String { return "#EXTINF:" }
    
    public let title: String?
    public let uri: String
    public let bitrate: EXT_X_BITRATE?
    
    public required init(text: String, tagType: any Tag.Type, extraParams: [String: Any]?) throws {
        // extinf tag has multi lines
        let lines = text.components(separatedBy: .newlines)

        let linesCount = EXTINF.linesCount(for: text)
        guard lines.count == linesCount else { 
            throw ParsingError.invalidTag(tagType.tag, expected: "exactly \(linesCount) lines of data", received: "more/less than \(linesCount) lines of data")
        }
        if linesCount == 3 {
            self.bitrate = try EXT_X_BITRATE(text: lines[1], tagType: EXT_X_BITRATE.self, extraParams: nil)
            self.uri = lines[2]
        } else {
            self.bitrate = nil
            self.uri = lines[1]
        }
        let trimmedURI = self.uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURI.isEmpty, !trimmedURI.hasPrefix("#") else {
            throw ParsingError.invalidTag(
                tagType.tag,
                expected: "non-tag media segment URI line",
                received: self.uri
            )
        }
        // remove comma and get optional title if exists
        var alteredText = lines[0]
        if let commaRange = lines[0].range(of: ",") {
            self.title = String(alteredText[commaRange.upperBound..<alteredText.endIndex])
            alteredText.removeSubrange(commaRange.lowerBound..<alteredText.endIndex)
        } else {
            self.title = nil
        }
        try super.init(text: alteredText, tagType: tagType, extraParams: extraParams)
    }
    
    public static func linesCount(for text: String) -> Int {
        let lines = text.components(separatedBy: .newlines)
        for line in lines {
            // for some reason Apple has #EXT-X-BITRATE tag in their own sample but there are no docs for it.
            // we parse this tag and put it inside EXTINF when exists.
            if line.hasPrefix(EXT_X_BITRATE.tag) {
                return 3
            }
        }
        return 2
    }
}

/// Repesents `EXT-X-KEY` tag.
public class EXT_X_KEY: BaseAttributedTag, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-KEY:" }
    
    static let methodAttributeKey = "METHOD"
    static let uriAttributeKey = "URI"
    static let ivAttributeKey = "IV"
    
    public var method: String {
        return self.attributes[EXT_X_KEY.methodAttributeKey] ?? ""
    }
    
    public var uri: String {
        return self.attributes[EXT_X_KEY.uriAttributeKey] ?? ""
    }
    
    public var iv: String {
        return self.attributes[EXT_X_KEY.ivAttributeKey] ?? ""
    }
    
    public required init(text: String, tagType: any Tag.Type, extraParams: [String: Any]?) throws {
        // METHOD is required by spec. URI is required only when METHOD != NONE. IV is optional.
        let attributesExtraParams: [String: Any] = [
            TagParamsKeys.attributesCount: 1,
            TagParamsKeys.attributesSeperator: ",",
            TagParamsKeys.attributesExtrasToRemove: ["\""],
            TagParamsKeys.attributesKeys: [EXT_X_KEY.methodAttributeKey]
        ]
        try super.init(text: text, tagType: tagType, extraParams: attributesExtraParams)
        // Conditional validation: when METHOD != NONE, URI must be provided
        if self.method.uppercased() != "NONE" && self.attributes[EXT_X_KEY.uriAttributeKey] == nil {
            throw ParsingError.invalidTag(
                tagType.tag,
                expected: "URI required when METHOD != NONE",
                received: "missing URI"
            )
        }
    }
}

/// Repesents `EXT-X-STREAM-INF` tag.
public class EXT_X_STREAM_INF: BaseAttributedTag, MultilineTag, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-STREAM-INF:" }
    
    static let bandwidthAttributeKey = "BANDWIDTH"
    static let resolutionAttributeKey = "RESOLUTION"
    static let audioAttributeKey = "AUDIO"
    static let programIdAttributeKey = "PROGRAM-ID"
    
    public let uri: String
    
    public var bandwidth: Int {
        return Int(self.attributes[EXT_X_STREAM_INF.bandwidthAttributeKey] ?? " ") ?? -1
    }
    
    public var resolution: String {
        return self.attributes[EXT_X_STREAM_INF.resolutionAttributeKey] ?? ""
    }
    
    public var audio: String? {
        return self.attributes[EXT_X_STREAM_INF.audioAttributeKey]
    }
    
    public var programId: Int? {
        return Int(self.attributes[EXT_X_STREAM_INF.programIdAttributeKey] ?? " ")
    }
    
    public required init(text: String, tagType: any Tag.Type, extraParams: [String: Any]?) throws {
        let attributesExtraParams: [String: Any] = [
            TagParamsKeys.attributesCount: 2,
            TagParamsKeys.attributesSeperator: ",",
            TagParamsKeys.attributesExtrasToRemove: ["\""],
            // RFC 8216 §4.3.4.2: only BANDWIDTH is required; RESOLUTION is optional
            // (e.g. audio-only variants).
            TagParamsKeys.attributesKeys: [
                EXT_X_STREAM_INF.bandwidthAttributeKey
            ]
        ]
        let multiline = text.components(separatedBy: .newlines)
        guard multiline.count == 2 else {
            throw ParsingError.invalidTag(tagType.tag,
                                          expected: "exactly 2 lines of data, 1 for tag and 1 for uri",
                                          received: "more/less than 2 lines of data")
        }
        let trimmedURI = multiline[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURI.isEmpty, !trimmedURI.hasPrefix("#") else {
            throw ParsingError.invalidTag(
                tagType.tag,
                expected: "non-tag variant stream URI line",
                received: multiline[1]
            )
        }
        self.uri = multiline[1]
        try super.init(text: multiline[0], tagType: tagType, extraParams: attributesExtraParams)
    }
    
    public static func linesCount(for text: String) -> Int {
        return 2
    }
}

/// Represents `#EXT-X-BYTERANGE:<n>[@<o>]`.
public class EXT_X_BYTERANGE: BaseTag, @unchecked Sendable {
    override public class var tag: String { "#EXT-X-BYTERANGE:" }

    public let length: Int
    public let offset: Int?

    public required init(text: String, tagType: any Tag.Type, extraParams: [String: Any]?) throws {
        let baseTag = try BaseTag(text: text, tagType: tagType, extraParams: nil)
        let value = baseTag.tagDataText.trimmingCharacters(in: .whitespaces)
        let parts = value.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let length = Int(parts[0]), length > 0 else {
            throw ParsingError.invalidTag(tagType.tag, expected: "positive length[@offset]", received: value)
        }
        self.length = length
        if parts.count == 2 {
            guard let offset = Int(parts[1]), offset >= 0 else {
                throw ParsingError.invalidTag(tagType.tag, expected: "non-negative offset", received: String(parts[1]))
            }
            self.offset = offset
        } else {
            self.offset = nil
        }
        try super.init(text: text, tagType: tagType, extraParams: extraParams)
    }
}

/// Represents `#EXT-X-MAP:URI="..."[,BYTERANGE="..."]`.
public class EXT_X_MAP: BaseAttributedTag, @unchecked Sendable {
    override public class var tag: String { "#EXT-X-MAP:" }

    public var uri: String { attributes["URI"] ?? "" }
    public var byteRange: String? { attributes["BYTERANGE"] }

    public required init(text: String, tagType: any Tag.Type, extraParams: [String: Any]?) throws {
        let attributesExtraParams: [String: Any] = [
            TagParamsKeys.attributesCount: 1,
            TagParamsKeys.attributesSeperator: ",",
            TagParamsKeys.attributesExtrasToRemove: ["\""],
            TagParamsKeys.attributesKeys: ["URI"]
        ]
        try super.init(text: text, tagType: tagType, extraParams: attributesExtraParams)
    }
}

/// Repesents `EXT-X-MEDIA` tag.
public class EXT_X_MEDIA: BaseAttributedTag, @unchecked Sendable {
    override public class var tag: String { return "#EXT-X-MEDIA:" }
    /// Media type of `EXT-X-MEDIA` tag (audio/video/subtitles/cc/invalid)
    public enum MediaType: String, Sendable {
        case audio = "AUDIO", video = "VIDEO", subtitles = "SUBTITLES", closedCaptions = "CLOSED-CAPTIONS", invalid
        
        var asPlaylistType: PlaylistType? {
            switch self {
            case .video: return .video
            case .audio: return .audio
            case .subtitles: return .subtitles
            case .closedCaptions: return nil
            case .invalid: return nil
            }
        }
    }
    
    static let typeAttributeKey = "TYPE"
    static let groupIdAttributeKey = "GROUP-ID"
    static let languageAttributeKey = "LANGUAGE"
    static let nameAttributeKey = "NAME"
    static let uriAttributeKey = "URI"
    
    public var mediaType: MediaType {
        return MediaType(rawValue: self.attributes[EXT_X_MEDIA.typeAttributeKey] ?? "") ?? .invalid
    }
    
    public var groupId: String {
        return self.attributes[EXT_X_MEDIA.groupIdAttributeKey] ?? ""
    }
    
    public var language: String {
        return self.attributes[EXT_X_MEDIA.languageAttributeKey] ?? ""
    }
    
    public var name: String {
        return self.attributes[EXT_X_MEDIA.nameAttributeKey] ?? ""
    }
    
    public var uri: String {
        return self.attributes[EXT_X_MEDIA.uriAttributeKey] ?? ""
    }
    
    public required init(text: String, tagType: any Tag.Type, extraParams: [String: Any]?) throws {
        let attributesExtraParams: [String: Any] = [
            TagParamsKeys.attributesCount: 2,
            TagParamsKeys.attributesSeperator: ",",
            TagParamsKeys.attributesExtrasToRemove: ["\""],
            TagParamsKeys.attributesKeys: [
                EXT_X_MEDIA.typeAttributeKey,
                EXT_X_MEDIA.groupIdAttributeKey
            ]
        ]
        try super.init(text: text, tagType: tagType, extraParams: attributesExtraParams)
    }
}

// swiftlint:enable all
