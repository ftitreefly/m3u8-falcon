//
//  Data+Extensions.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/11/7.
//

import Foundation

extension Data {
    /// Initializes Data from a hexadecimal string
    /// 
    /// This initializer converts a hexadecimal string representation into Data.
    /// The string should contain only hexadecimal characters (0-9, a-f, A-F).
    /// 
    /// - Parameter hexString: A hexadecimal string (e.g., "0123456789abcdef")
    /// 
    /// ## Usage Example
    /// ```swift
    /// let data = Data(hexString: "48656c6c6f")  // "Hello" in hex
    /// let key = Data(hexString: "0123456789abcdef0123456789abcdef")
    /// ```
    init?(hexString: String) {
        // Remove any whitespace
        let cleanString = hexString.replacingOccurrences(of: " ", with: "")
        
        // Check if string length is even
        guard cleanString.count % 2 == 0 else {
            return nil
        }
        
        var data = Data(capacity: cleanString.count / 2)
        
        var index = cleanString.startIndex
        while index < cleanString.endIndex {
            let nextIndex = cleanString.index(index, offsetBy: 2)
            let byteString = cleanString[index..<nextIndex]
            
            guard let byte = UInt8(byteString, radix: 16) else {
                return nil
            }
            
            data.append(byte)
            index = nextIndex
        }
        
        self = data
    }
    
    /// Converts Data to a hexadecimal string representation
    /// 
    /// This method converts the data bytes into a hexadecimal string.
    /// 
    /// - Parameter uppercase: Whether to use uppercase letters (default: false)
    /// 
    /// - Returns: A hexadecimal string representation of the data
    /// 
    /// ## Usage Example
    /// ```swift
    /// let data = Data([0x48, 0x65, 0x6c, 0x6c, 0x6f])
    /// print(data.hexString())  // "48656c6c6f"
    /// print(data.hexString(uppercase: true))  // "48656C6C6F"
    /// ```
    func hexString(uppercase: Bool = false) -> String {
        let format = uppercase ? "%02X" : "%02x"
        return map { String(format: format, $0) }.joined()
    }
}

// MARK: - Text Decoding

extension Data {
    /// Decodes downloaded text (playlists, HTML pages) as robustly as possible.
    ///
    /// 1. A UTF-8 BOM is skipped and strict UTF-8 is tried first (RFC 8216 mandates UTF-8).
    /// 2. Content with a UTF-16 BOM is decoded as UTF-16.
    /// 3. Otherwise the bytes are decoded as UTF-8 with invalid sequences replaced by
    ///    U+FFFD. Tags, attributes and (ASCII) URIs stay intact; only text such as
    ///    titles in legacy encodings (e.g. GBK) degrades.
    ///
    /// - Returns: The decoded text and whether replacement characters had to be used.
    func decodedText() -> (text: String, isLossy: Bool) {
        var bytes = self[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes = bytes.dropFirst(3)
        }
        if let strict = String(data: Data(bytes), encoding: .utf8) {
            return (strict, false)
        }
        if starts(with: [0xFF, 0xFE]) || starts(with: [0xFE, 0xFF]),
           let utf16 = String(data: self, encoding: .utf16) {
            return (utf16, false)
        }
        return (String(decoding: bytes, as: UTF8.self), true)
    }
}
