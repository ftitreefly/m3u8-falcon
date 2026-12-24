//
//  SegmentEncryption.swift
//  M3U8Falcon
//
//  Per-segment encryption info derived from a media playlist, and a key store
//  that fetches each key once (with the configured headers and retry policy).
//

import Foundation

/// How a single media segment is encrypted (METHOD=AES-128).
struct SegmentEncryption: Sendable, Equatable {
    enum KeySource: Sendable, Equatable, Hashable {
        /// Fetched from the playlist's key URI
        case remote(URL)
        /// Supplied by the user (`DecryptionStrategy.customAES128`)
        case provided(Data)
    }

    let key: KeySource
    /// 16-byte IV: explicit `IV=` attribute, user-supplied IV, or the media sequence number
    let iv: Data
}

/// Result of analysing a playlist's `#EXT-X-KEY` tags.
struct EncryptionPlan: Sendable, Equatable {
    /// One entry per media segment, in playlist order (`nil` = not encrypted)
    let segments: [SegmentEncryption?]
    /// Active AES-128 encryption at the `#EXT-X-MAP` tag governing each segment (`nil` = unencrypted init section)
    let initializations: [SegmentEncryption?]
    /// The playlist uses a method we do not decrypt in-process (SAMPLE-AES);
    /// FFmpeg has to decrypt while combining
    let requiresFFmpegDecryption: Bool
    /// SAMPLE-AES keys to fetch with the configured headers before FFmpeg runs
    let ffmpegKeys: [SegmentEncryption]

    var isEncrypted: Bool {
        requiresFFmpegDecryption
            || segments.contains { $0 != nil }
            || initializations.contains { $0 != nil }
    }

    /// Builds the plan following RFC 8216 §4.3.2.4:
    /// - a key applies to all following segments until the next `#EXT-X-KEY`;
    ///   `METHOD=NONE` ends encryption
    /// - consecutive `#EXT-X-KEY` tags offer the same key in different `KEYFORMAT`s;
    ///   only `identity` (the default) can be used without DRM
    /// - without an `IV` attribute, the IV is the segment's media sequence number
    ///
    /// - Parameters:
    ///   - content: Media playlist text
    ///   - baseURL: Base URL for relative key URIs
    ///   - strategy: A custom key/IV replaces the playlist's key/IV for AES-128 segments
    /// - Throws: `ProcessingError.unsupportedEncryption` for DRM-only or unknown methods,
    ///   `ProcessingError.invalidDecryptionKey` for unusable key URIs or IVs
    static func make(content: String, baseURL: URL?, strategy: DecryptionStrategy) throws -> EncryptionPlan {
        let customKey = try strategy.customKeyData()
        let customIV = try strategy.customIVData()

        enum ActiveKey {
            case aes128(uri: String?, iv: Data?)
            case ffmpegOnly(uri: String?, iv: Data?)
            case unsupported(String)
        }

        var mediaSequence = 0
        var segmentIndex = 0
        var active: ActiveKey?
        var activeMapEncryption: SegmentEncryption?
        var requiresFFmpeg = false
        var result: [SegmentEncryption?] = []
        var initResult: [SegmentEncryption?] = []
        var ffmpegKeys: [SegmentEncryption] = []

        // State of the current group of consecutive #EXT-X-KEY tags
        var inKeyGroup = false
        var groupIdentity: ActiveKey??   // .some(nil) = identity METHOD=NONE
        var groupOther: String?          // first non-identity (DRM) tag of the group

        func closeKeyGroup() {
            guard inKeyGroup else { return }
            inKeyGroup = false
            if let identity = groupIdentity {
                active = identity
            } else if let drm = groupOther {
                active = .unsupported(drm)
            }
            groupIdentity = nil
            groupOther = nil
        }

        let lines = M3U8Parser.normalizedLines(content)
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("#EXT-X-KEY:") {
                inKeyGroup = true
                let attributes = EXT_X_KEY.getAttributes(
                    from: String(line.dropFirst("#EXT-X-KEY:".count)), seperatedBy: ",", extrasToRemove: ["\""])
                let method = (attributes["METHOD"] ?? "NONE").uppercased()
                let keyFormat = attributes["KEYFORMAT"] ?? "identity"
                guard keyFormat.lowercased() == "identity" else {
                    if method != "NONE", groupOther == nil {
                        groupOther = "METHOD=\(method), KEYFORMAT=\(keyFormat)"
                    }
                    index += 1
                    continue
                }
                switch method {
                case "NONE":
                    groupIdentity = .some(nil)
                case "AES-128":
                    let iv = try attributes["IV"].map { try Self.parseIV($0) }
                    groupIdentity = .some(.aes128(uri: attributes["URI"], iv: iv))
                case "SAMPLE-AES", "SAMPLE-AES-CTR":
                    let iv = try attributes["IV"].map { try Self.parseIV($0) }
                    groupIdentity = .some(.ffmpegOnly(uri: attributes["URI"], iv: iv))
                default:
                    groupIdentity = .some(.unsupported("METHOD=\(method)"))
                }
                index += 1
                continue
            }
            closeKeyGroup()

            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)
                    .trimmingCharacters(in: .whitespaces)) ?? 0
                index += 1
            } else if line.hasPrefix(EXT_X_MAP.tag) {
                switch active {
                case nil, .ffmpegOnly:
                    activeMapEncryption = nil
                case .unsupported(let description):
                    throw ProcessingError.unsupportedEncryption(description)
                case .aes128(let uri, let explicitIV):
                    let source: SegmentEncryption.KeySource
                    if let customKey {
                        source = .provided(customKey)
                    } else {
                        guard let uri, let keyURL = DefaultTaskManager.resolveURI(uri, relativeTo: baseURL) else {
                            throw ProcessingError.invalidDecryptionKey("missing or invalid key URI '\(uri ?? "")'")
                        }
                        source = .remote(keyURL)
                    }
                    let mapIV = customIV ?? explicitIV ?? Self.sequenceIV(mediaSequence + segmentIndex)
                    activeMapEncryption = SegmentEncryption(key: source, iv: mapIV)
                }
                index += 1
            } else if line.hasPrefix(EXTINF.tag) {
                guard index + 1 < lines.count,
                      !lines[index + 1].hasPrefix("#"),
                      (try? TagCreation.createTag(EXTINF.self, text: "\(line)\n\(lines[index + 1])")) != nil else {
                    index += (index + 1 < lines.count && !lines[index + 1].hasPrefix("#")) ? 2 : 1
                    continue
                }
                defer {
                    segmentIndex += 1
                    index += 2
                }
                initResult.append(activeMapEncryption)
                switch active {
                case nil:
                    result.append(nil)
                case .ffmpegOnly(let uri, let explicitIV):
                    requiresFFmpeg = true
                    let source: SegmentEncryption.KeySource
                    if let customKey {
                        source = .provided(customKey)
                    } else {
                        guard let uri, let keyURL = DefaultTaskManager.resolveURI(uri, relativeTo: baseURL) else {
                            throw ProcessingError.invalidDecryptionKey("missing or invalid key URI '\(uri ?? "")'")
                        }
                        source = .remote(keyURL)
                    }
                    let iv = customIV ?? explicitIV ?? Self.sequenceIV(mediaSequence + segmentIndex)
                    ffmpegKeys.append(SegmentEncryption(key: source, iv: iv))
                    result.append(nil)
                case .unsupported(let description):
                    throw ProcessingError.unsupportedEncryption(description)
                case .aes128(let uri, let explicitIV):
                    let source: SegmentEncryption.KeySource
                    if let customKey {
                        source = .provided(customKey)
                    } else {
                        guard let uri, let keyURL = DefaultTaskManager.resolveURI(uri, relativeTo: baseURL) else {
                            throw ProcessingError.invalidDecryptionKey("missing or invalid key URI '\(uri ?? "")'")
                        }
                        source = .remote(keyURL)
                    }
                    let iv = customIV ?? explicitIV ?? Self.sequenceIV(mediaSequence + segmentIndex)
                    result.append(SegmentEncryption(key: source, iv: iv))
                }
            } else {
                index += 1
            }
        }
        return EncryptionPlan(
            segments: result,
            initializations: initResult,
            requiresFFmpegDecryption: requiresFFmpeg,
            ffmpegKeys: ffmpegKeys
        )
    }

    /// IV derived from a media sequence number: 128-bit big-endian integer.
    static func sequenceIV(_ sequence: Int) -> Data {
        var iv = Data(count: 16)
        var value = UInt64(truncatingIfNeeded: sequence)
        for index in stride(from: 15, through: 8, by: -1) {
            iv[index] = UInt8(value & 0xff)
            value >>= 8
        }
        return iv
    }

    /// Parses an `IV=0x...` attribute (hex, optional 0x prefix, left-padded to 16 bytes).
    static func parseIV(_ value: String) throws -> Data {
        let digits = value.normalizedHexDigits
        guard !digits.isEmpty, digits.count <= 32,
              let bytes = Data(hexString: String(repeating: "0", count: 32 - digits.count) + digits) else {
            throw ProcessingError.invalidDecryptionKey("invalid IV '\(value)'")
        }
        return bytes
    }
}

extension DecryptionStrategy {
    /// User-supplied key bytes, if any
    func customKeyData() throws -> Data? {
        guard case .customAES128(let key, _) = self else { return nil }
        let digits = key.normalizedHexDigits
        guard !digits.isEmpty else { return nil }
        guard digits.count == 32, let data = Data(hexString: digits) else {
            throw ProcessingError.invalidHexString(key)
        }
        return data
    }

    /// User-supplied IV bytes, if any
    func customIVData() throws -> Data? {
        guard case .customAES128(_, let iv?) = self, !iv.normalizedHexDigits.isEmpty else { return nil }
        return try EncryptionPlan.parseIV(iv)
    }
}

/// Fetches and caches decryption keys. Concurrent requests for the same key share
/// one download; keys are fetched with the downloader's headers and retry policy.
actor KeyStore {
    private let fetch: @Sendable (URL) async throws -> Data
    private var cache: [SegmentEncryption.KeySource: Task<Data, Error>] = [:]
    private var orderedSources: [SegmentEncryption.KeySource] = []

    init(fetch: @escaping @Sendable (URL) async throws -> Data) {
        self.fetch = fetch
    }

    func key(for source: SegmentEncryption.KeySource) async throws -> Data {
        if let existing = cache[source] {
            return try await existing.value
        }
        let fetch = self.fetch
        let task = Task<Data, Error> {
            switch source {
            case .provided(let data):
                return data
            case .remote(let url):
                do {
                    return try Self.normalizeKey(try await fetch(url), from: url)
                } catch let error as NetworkError where error.statusCode == 401 || error.statusCode == 403 {
                    // Key servers commonly check Referer/Cookie/Authorization
                    throw ProcessingError.invalidDecryptionKey(
                        "the key request to \(url.absoluteString) was refused (HTTP \(error.statusCode ?? 0)); "
                            + "the site probably requires headers such as Referer or Cookie "
                            + "(CLI: -H 'Referer: ...', library: DIConfiguration.addingHeaders)")
                }
            }
        }
        if !orderedSources.contains(source) {
            orderedSources.append(source)
        }
        cache[source] = task
        do {
            return try await task.value
        } catch {
            cache[source] = nil // allow a later retry
            throw error
        }
    }

    /// Returns all successfully resolved keys in the order they were first requested.
    func resolvedKeys() async -> [(source: SegmentEncryption.KeySource, data: Data)] {
        var results: [(SegmentEncryption.KeySource, Data)] = []
        for source in orderedSources {
            if let task = cache[source], let data = try? await task.value {
                results.append((source, data))
            }
        }
        return results
    }

    /// Accepts raw 16-byte keys and, leniently, 32-character hex keys.
    static func normalizeKey(_ data: Data, from url: URL) throws -> Data {
        if data.count == 16 { return data }
        if data.count >= 32,
           let text = String(data: data, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines),
           text.count == 32, let decoded = Data(hexString: text) {
            return decoded
        }
        throw ProcessingError.invalidDecryptionKey(
            "key from \(url.absoluteString) has \(data.count) bytes, expected 16")
    }
}
