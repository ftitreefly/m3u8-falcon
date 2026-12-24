//
//  SegmentSanitizer.swift
//  M3U8Falcon
//
//  Detects and strips disguised non-media prefixes (e.g. fake 1x1 BMP, PNG, GIF,
//  JPEG, WebP headers or padding bytes prepended by image CDNs) located ahead of
//  an aligned MPEG-TS (188-byte) packet stream, while leaving clean MPEG-TS,
//  fMP4/MP4, ID3, and ADTS audio segments untouched.
//

import Foundation

enum SegmentSanitizer {
    /// Standard MPEG-TS packet length in bytes (ISO/IEC 13818-1).
    static let tsPacketSize = 188

    /// MPEG-TS sync byte (`'G'`).
    static let tsSyncByte: UInt8 = 0x47

    /// Maximum prefix window scanned for a disguised header (256 KiB).
    static let maxScanBytes = 262_144

    /// Inspects `data` and returns the byte offset where the real MPEG-TS packet
    /// stream begins, or `nil` if `data` already starts with a valid media container
    /// (clean MPEG-TS at offset 0, ISO BMFF / fMP4, ID3, ADTS, AC-3, WebVTT) or does
    /// not contain an aligned MPEG-TS stream.
    static func mpegTSPayloadOffset(in data: Data) -> Int? {
        guard data.count >= tsPacketSize else { return nil }

        return data.withUnsafeBytes { rawBuffer -> Int? in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return nil
            }
            let count = rawBuffer.count

            // 1. Already clean MPEG-TS at byte 0 (note: "GIF8" starts with 0x47 'G', excluded inside helper)
            if isAlignedMPEGTS(base, count: count, offset: 0) {
                return nil
            }

            // 2. Native non-TS media segment formats that must never be modified
            if isKnownNonTSMediaHeader(base, count: count) {
                return nil
            }

            // 3. Scan leading window for disguised prefix ahead of aligned 188-byte MPEG-TS packets
            let limit = min(count - tsPacketSize, maxScanBytes)
            guard limit >= 1 else { return nil }

            for offset in 1...limit where base[offset] == tsSyncByte {
                if isAlignedMPEGTS(base, count: count, offset: offset) {
                    return offset
                }
            }
            return nil
        }
    }

    /// Strips a disguised non-TS header from `fileURL` in place if one is detected.
    ///
    /// - Parameter fileURL: Local segment file URL.
    /// - Returns: Number of leading bytes stripped (`0` when the file was left untouched).
    @discardableResult
    static func sanitizeSegmentFileIfNeeded(at fileURL: URL) throws -> Int {
        let handle = try FileHandle(forReadingFrom: fileURL)
        let probeData: Data
        do {
            probeData = try handle.read(upToCount: maxScanBytes + tsPacketSize * 4) ?? Data()
            try? handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        guard let offset = mpegTSPayloadOffset(in: probeData), offset > 0 else {
            return 0
        }

        let fullData = try Data(contentsOf: fileURL)
        guard offset < fullData.count else { return 0 }
        try fullData.subdata(in: offset..<fullData.count).write(to: fileURL, options: .atomic)
        return offset
    }

    // MARK: - Private Helpers

    /// Verifies that `offset` begins a sequence of valid 188-byte MPEG-TS packets.
    private static func isAlignedMPEGTS(
        _ bytes: UnsafePointer<UInt8>, count: Int, offset: Int
    ) -> Bool {
        let remaining = count - offset
        guard remaining >= tsPacketSize else { return false }

        // "GIF87a" / "GIF89a" starts with ASCII 'G' (0x47); never mistake a GIF header for a TS sync byte.
        if remaining >= 4,
           bytes[offset] == 0x47,
           bytes[offset + 1] == 0x49,
           bytes[offset + 2] == 0x46,
           bytes[offset + 3] == 0x38 {
            return false
        }

        let availablePackets = remaining / tsPacketSize
        let packetsToCheck = min(availablePackets, 4)

        // When only a single packet fits in the buffer, require PAT PID 0x0000 to avoid false positives.
        if packetsToCheck == 1 {
            guard isValidTSPacketHeader(bytes, at: offset) else { return false }
            let pid = (UInt16(bytes[offset + 1] & 0x1F) << 8) | UInt16(bytes[offset + 2])
            return pid == 0x0000
        }

        for index in 0..<packetsToCheck {
            let packetStart = offset + index * tsPacketSize
            if !isValidTSPacketHeader(bytes, at: packetStart) {
                return false
            }
        }
        return true
    }

    /// Checks MPEG-TS 4-byte packet header invariants:
    /// - sync byte == `0x47`
    /// - `transport_error_indicator` (bit 7 of byte 1) == `0`
    /// - `adaptation_field_control` (bits 4..5 of byte 3) != `0b00` (reserved by ISO/IEC 13818-1)
    private static func isValidTSPacketHeader(_ bytes: UnsafePointer<UInt8>, at offset: Int) -> Bool {
        bytes[offset] == tsSyncByte
            && (bytes[offset + 1] & 0x80) == 0
            && (bytes[offset + 3] & 0x30) != 0
    }

    /// Recognizes native fMP4/MP4 boxes, WebVTT, ADTS AAC, AC-3, and ID3 audio segments.
    private static func isKnownNonTSMediaHeader(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        // ISO BMFF (fMP4 / MP4): [4-byte size][4-byte box type]
        if count >= 8 {
            let boxType = (
                UInt32(bytes[4]) << 24 |
                UInt32(bytes[5]) << 16 |
                UInt32(bytes[6]) << 8 |
                UInt32(bytes[7])
            )
            switch boxType {
            case 0x66747970, // "ftyp"
                 0x73747970, // "styp"
                 0x6D6F6F66, // "moof"
                 0x6D6F6F76, // "moov"
                 0x73696478, // "sidx"
                 0x656D7367, // "emsg"
                 0x66726565, // "free"
                 0x736B6970: // "skip"
                return true
            default:
                break
            }
        }

        // Packed audio with leading ID3v2 tag ("ID3") followed by ADTS / AC-3 (RFC 8216 §3.4)
        if count >= 10, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 {
            let tagSize = (
                (Int(bytes[6] & 0x7F) << 21) |
                (Int(bytes[7] & 0x7F) << 14) |
                (Int(bytes[8] & 0x7F) << 7) |
                Int(bytes[9] & 0x7F)
            )
            let payloadStart = 10 + tagSize
            if payloadStart + 2 <= count {
                // ADTS syncword 0xFFFx or AC-3 syncword 0x0B77
                if (bytes[payloadStart] == 0xFF && (bytes[payloadStart + 1] & 0xF6) == 0xF0)
                    || (bytes[payloadStart] == 0x0B && bytes[payloadStart + 1] == 0x77) {
                    return true
                }
            } else {
                return true
            }
        }

        // Raw ADTS AAC (0xFFFx — note JPEG is 0xFFD8, where 0xD8 & 0xF6 == 0xD0 != 0xF0)
        if count >= 2, bytes[0] == 0xFF, (bytes[1] & 0xF6) == 0xF0 {
            return true
        }

        // Raw AC-3 / E-AC-3 syncword (0x0B77)
        if count >= 2, bytes[0] == 0x0B, bytes[1] == 0x77 {
            return true
        }

        // WebVTT subtitle segment ("WEBVTT")
        if count >= 6,
           bytes[0] == 0x57, bytes[1] == 0x45, bytes[2] == 0x42,
           bytes[3] == 0x56, bytes[4] == 0x54, bytes[5] == 0x54 {
            return true
        }

        return false
    }
}
