//
//  AES128CBC.swift
//  M3U8Falcon
//
//  AES-128-CBC decryption for HLS segments (RFC 8216 §4.3.2.4, METHOD=AES-128).
//  Uses CommonCrypto on Apple platforms (hardware accelerated) and a portable
//  table-based implementation elsewhere (e.g. Linux, where CommonCrypto is absent).
//

import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// swiftlint:disable identifier_name function_parameter_count

/// AES-128 in CBC mode, decryption only.
enum AES128CBC {
    /// Decrypts `data`.
    ///
    /// - Parameters:
    ///   - data: Ciphertext; its length must be a positive multiple of 16
    ///   - key: 16-byte key
    ///   - iv: 16-byte initialization vector
    ///   - removePadding: Strip PKCS#7 padding (HLS segments are always padded)
    /// - Throws: `ProcessingError.invalidDecryptionKey` for wrong key/IV sizes,
    ///   `ProcessingError.decryptionFailed` for malformed ciphertext or bad padding
    ///   (usually a wrong key or IV)
    static func decrypt(_ data: Data, key: Data, iv: Data, removePadding: Bool = true) throws -> Data {
        guard key.count == 16 else {
            throw ProcessingError.invalidDecryptionKey("AES-128 key must be 16 bytes, got \(key.count)")
        }
        guard iv.count == 16 else {
            throw ProcessingError.invalidDecryptionKey("AES-128 IV must be 16 bytes, got \(iv.count)")
        }
        guard !data.isEmpty, data.count % 16 == 0 else {
            throw ProcessingError.decryptionFailed("ciphertext length \(data.count) is not a multiple of 16")
        }
        let plain = decryptBlocks(data, key: key, iv: iv)
        return removePadding ? try stripPKCS7(plain) : plain
    }

    static func stripPKCS7(_ data: Data) throws -> Data {
        guard let last = data.last, (1...16).contains(Int(last)), Int(last) <= data.count,
              data.suffix(Int(last)).allSatisfy({ $0 == last }) else {
            throw ProcessingError.decryptionFailed("invalid PKCS#7 padding (wrong key or IV?)")
        }
        return data.dropLast(Int(last))
    }

    // MARK: - Block decryption (no padding handling)

    #if canImport(CommonCrypto)
    private static func decryptBlocks(_ data: Data, key: Data, iv: Data) -> Data {
        var output = Data(count: data.count)
        var produced = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                            keyBytes.baseAddress, kCCKeySizeAES128, ivBytes.baseAddress,
                            input.baseAddress, data.count,
                            out.baseAddress, data.count, &produced)
                    }
                }
            }
        }
        // Inputs were validated above, so CCCrypt cannot fail for size reasons
        precondition(status == kCCSuccess && produced == data.count, "CCCrypt failed: \(status)")
        return output
    }
    #else
    private static func decryptBlocks(_ data: Data, key: Data, iv: Data) -> Data {
        PortableAES128(key: [UInt8](key)).decryptCBC([UInt8](data), iv: [UInt8](iv))
    }
    #endif
}

// MARK: - Portable implementation

/// Table-based AES-128 decryption (inverse cipher with T-tables, as in OpenSSL's
/// `aes_core.c`). Tables are derived at startup from the field arithmetic instead of
/// being hard-coded. Compiled on all platforms so it can be tested everywhere.
final class PortableAES128 {
    /// Decryption key schedule (44 words)
    private let roundKeys: UnsafeMutablePointer<UInt32>

    init(key: [UInt8]) {
        precondition(key.count == 16)
        let tables = Tables.shared
        // Encryption key schedule (FIPS-197 §5.2)
        var w = [UInt32](repeating: 0, count: 44)
        for i in 0..<4 {
            w[i] = UInt32(key[4 * i]) << 24 | UInt32(key[4 * i + 1]) << 16
                | UInt32(key[4 * i + 2]) << 8 | UInt32(key[4 * i + 3])
        }
        var rcon: UInt8 = 0x01
        for i in 4..<44 {
            var temp = w[i - 1]
            if i % 4 == 0 {
                temp = (temp << 8) | (temp >> 24) // RotWord
                temp = tables.subWord(temp) ^ (UInt32(rcon) << 24)
                rcon = Tables.xtime(rcon)
            }
            w[i] = w[i - 4] ^ temp
        }
        // Decryption schedule: reverse round order, InvMixColumns on rounds 1...9
        roundKeys = .allocate(capacity: 44)
        for round in 0...10 {
            for j in 0..<4 { roundKeys[4 * round + j] = w[4 * (10 - round) + j] }
        }
        for i in 4..<40 {
            let word = roundKeys[i]
            roundKeys[i] = tables.td[Int(tables.sbox[Int(word >> 24)])]
                ^ tables.td[256 + Int(tables.sbox[Int((word >> 16) & 0xff)])]
                ^ tables.td[512 + Int(tables.sbox[Int((word >> 8) & 0xff)])]
                ^ tables.td[768 + Int(tables.sbox[Int(word & 0xff)])]
        }
    }

    deinit {
        roundKeys.deallocate()
    }

    func decryptCBC(_ input: [UInt8], iv: [UInt8]) -> Data {
        precondition(input.count % 16 == 0 && iv.count == 16)
        var output = [UInt8](repeating: 0, count: input.count)
        input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                iv.withUnsafeBufferPointer { ivBytes in
                    guard let src = src.baseAddress, let dst = dst.baseAddress, let ivBytes = ivBytes.baseAddress else { return }
                    Self.decryptBlocks(
                        src: src, dst: dst, count: input.count, iv: ivBytes,
                        rk: roundKeys, td: Tables.shared.td, inv: Tables.shared.invSboxPointer)
                }
            }
        }
        return Data(output)
    }

    /// The hot loop, on raw pointers (~165 MB/s in release builds on x86-64).
    /// Unoptimized (debug) builds are much slower (a few MB/s); on Apple platforms
    /// CommonCrypto is used instead, so this only matters for debug builds on Linux.
    /// All table indices are masked to 0...255; `count` is a multiple of 16.
    private static func decryptBlocks(
        src: UnsafePointer<UInt8>, dst: UnsafeMutablePointer<UInt8>, count: Int,
        iv: UnsafePointer<UInt8>, rk: UnsafePointer<UInt32>,
        td: UnsafePointer<UInt32>, inv: UnsafePointer<UInt8>
    ) {
        let td0 = td, td1 = td + 256, td2 = td + 512, td3 = td + 768
        var prev0 = load(iv), prev1 = load(iv + 4), prev2 = load(iv + 8), prev3 = load(iv + 12)
        var offset = 0
        while offset < count {
            let p = src + offset
            let c0 = load(p), c1 = load(p + 4), c2 = load(p + 8), c3 = load(p + 12)
            var s0 = c0 ^ rk[0], s1 = c1 ^ rk[1], s2 = c2 ^ rk[2], s3 = c3 ^ rk[3]
            var k = 4
            while k < 40 {
                let t0 = td0[Int(s0 >> 24)] ^ td1[Int((s3 >> 16) & 0xff)] ^ td2[Int((s2 >> 8) & 0xff)] ^ td3[Int(s1 & 0xff)] ^ rk[k]
                let t1 = td0[Int(s1 >> 24)] ^ td1[Int((s0 >> 16) & 0xff)] ^ td2[Int((s3 >> 8) & 0xff)] ^ td3[Int(s2 & 0xff)] ^ rk[k + 1]
                let t2 = td0[Int(s2 >> 24)] ^ td1[Int((s1 >> 16) & 0xff)] ^ td2[Int((s0 >> 8) & 0xff)] ^ td3[Int(s3 & 0xff)] ^ rk[k + 2]
                let t3 = td0[Int(s3 >> 24)] ^ td1[Int((s2 >> 16) & 0xff)] ^ td2[Int((s1 >> 8) & 0xff)] ^ td3[Int(s0 & 0xff)] ^ rk[k + 3]
                s0 = t0; s1 = t1; s2 = t2; s3 = t3
                k += 4
            }
            let q = dst + offset
            store(lastRound(s0, s3, s2, s1, inv) ^ rk[40] ^ prev0, q)
            store(lastRound(s1, s0, s3, s2, inv) ^ rk[41] ^ prev1, q + 4)
            store(lastRound(s2, s1, s0, s3, inv) ^ rk[42] ^ prev2, q + 8)
            store(lastRound(s3, s2, s1, s0, inv) ^ rk[43] ^ prev3, q + 12)
            prev0 = c0; prev1 = c1; prev2 = c2; prev3 = c3
            offset += 16
        }
    }

    @inline(__always)
    private static func lastRound(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ inv: UnsafePointer<UInt8>) -> UInt32 {
        UInt32(inv[Int(a >> 24)]) << 24 | UInt32(inv[Int((b >> 16) & 0xff)]) << 16
            | UInt32(inv[Int((c >> 8) & 0xff)]) << 8 | UInt32(inv[Int(d & 0xff)])
    }

    @inline(__always)
    private static func load(_ p: UnsafePointer<UInt8>) -> UInt32 {
        UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3])
    }

    @inline(__always)
    private static func store(_ value: UInt32, _ p: UnsafeMutablePointer<UInt8>) {
        p[0] = UInt8(truncatingIfNeeded: value >> 24)
        p[1] = UInt8(truncatingIfNeeded: value >> 16)
        p[2] = UInt8(truncatingIfNeeded: value >> 8)
        p[3] = UInt8(truncatingIfNeeded: value)
    }

    /// S-boxes and inverse-cipher T-tables, computed once and kept for the process lifetime.
    private final class Tables: @unchecked Sendable {
        static let shared = Tables()

        let sbox: [UInt8]
        /// Td0...Td3 stored contiguously (4 x 256 words); never deallocated
        let td: UnsafeMutablePointer<UInt32>
        /// Inverse S-box; never deallocated
        let invSboxPointer: UnsafeMutablePointer<UInt8>

        static func xtime(_ a: UInt8) -> UInt8 {
            (a << 1) ^ (a & 0x80 != 0 ? 0x1b : 0)
        }

        static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
            var a = a, b = b, product: UInt8 = 0
            while b != 0 {
                if b & 1 != 0 { product ^= a }
                a = xtime(a)
                b >>= 1
            }
            return product
        }

        private init() {
            // S-box from multiplicative inverses in GF(2^8) + affine transform (FIPS-197 §5.1.1)
            var sbox = [UInt8](repeating: 0, count: 256)
            var p: UInt8 = 1, q: UInt8 = 1
            repeat {
                p = p ^ (p << 1) ^ (p & 0x80 != 0 ? 0x1b : 0)      // p *= 3
                q ^= q << 1; q ^= q << 2; q ^= q << 4                // q /= 3
                if q & 0x80 != 0 { q ^= 0x09 }
                func rotl(_ x: UInt8, _ n: UInt8) -> UInt8 { (x << n) | (x >> (8 - n)) }
                sbox[Int(p)] = q ^ rotl(q, 1) ^ rotl(q, 2) ^ rotl(q, 3) ^ rotl(q, 4) ^ 0x63
            } while p != 1
            sbox[0] = 0x63
            self.sbox = sbox

            invSboxPointer = .allocate(capacity: 256)
            for i in 0..<256 { invSboxPointer[Int(sbox[i])] = UInt8(i) }

            td = .allocate(capacity: 1024)
            func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
            for i in 0..<256 {
                let s = invSboxPointer[i]
                let word = UInt32(Self.multiply(s, 0x0e)) << 24 | UInt32(Self.multiply(s, 0x09)) << 16
                    | UInt32(Self.multiply(s, 0x0d)) << 8 | UInt32(Self.multiply(s, 0x0b))
                td[i] = word
                td[256 + i] = rotr(word, 8)
                td[512 + i] = rotr(word, 16)
                td[768 + i] = rotr(word, 24)
            }
        }

        func subWord(_ w: UInt32) -> UInt32 {
            UInt32(sbox[Int(w >> 24)]) << 24 | UInt32(sbox[Int((w >> 16) & 0xff)]) << 16
                | UInt32(sbox[Int((w >> 8) & 0xff)]) << 8 | UInt32(sbox[Int(w & 0xff)])
        }
    }
}

// swiftlint:enable identifier_name function_parameter_count
