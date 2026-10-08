//
//  DefaultFileSystemService.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/7/13.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - Default File System Service

/// Default implementation of basic filesystem utilities
/// 
/// This service wraps `FileManager` with a small, testable API used across
/// the library. It also implements `PathProviderProtocol` for common paths.
/// 
/// This implementation uses `FileManager.default` directly rather than storing
/// a reference, which is safe since `FileManager.default` is thread-safe.
public struct DefaultFileSystemService: FileSystemServiceProtocol, PathProviderProtocol {
    // MARK: - Constants
    
    /// Maximum number of attempts to create a temporary directory
    private static let maxTemporaryDirectoryAttempts = 5
    
    /// Base delay in seconds for exponential backoff retry (10ms)
    private static let retryBaseDelay: TimeInterval = 0.01

    /// Temporary directory name
    private static let temporaryDirectoryPrefix = "M3U8Falcon_"
    
    public init() {}
    
    /// Creates a directory at the given URL
    /// 
    /// - Parameters:
    ///   - url: Destination directory URL
    ///   - withIntermediateDirectories: Whether to create missing intermediates
    /// - Throws: Foundation errors (e.g., `CocoaError`) from `FileManager` on failure
    public func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: withIntermediateDirectories
        )
    }
    
    /// Checks if a file/directory exists at URL
    /// 
    /// - Parameter url: Target URL
    /// - Returns: `true` if the path exists, otherwise `false`
    public func fileExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
    
    /// Removes a file or directory
    /// 
    /// - Parameter url: URL to remove
    /// - Throws: Foundation errors (e.g., `CocoaError`) from `FileManager` on failure
    public func removeItem(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }
    
    /// Creates a new, empty temporary directory that is exclusively owned by the caller
    /// 
    /// The directory name is `M3U8Falcon_<salt-hash>_<UUID>` (or `M3U8Falcon_<UUID>`
    /// without a salt). The salt only makes names recognizable; uniqueness comes from
    /// the UUID. The directory is created with `withIntermediateDirectories: false`,
    /// which fails if the path already exists, so an existing directory is **never**
    /// returned. This matters because callers delete the directory when they are done:
    /// two concurrent downloads of the same URL must not share (and delete) one directory.
    /// 
    /// Transient failures are retried up to `maxTemporaryDirectoryAttempts` times.
    /// 
    /// - Parameter saltString: Optional string (e.g. the playlist URL) used to make the
    ///   directory name recognizable
    /// - Returns: URL of the newly created directory
    /// - Throws: Foundation errors (e.g., `CocoaError`) from `FileManager` on failure
    public func createTemporaryDirectory(_ saltString: String? = nil) throws -> URL {
        let base = FileManager.default.temporaryDirectory
        let saltPart = saltString.map { "\(Self.stableHashString(for: $0).prefix(16))_" } ?? ""
        var lastError: Error?
        
        for attempt in 0..<Self.maxTemporaryDirectoryAttempts {
            let name = Self.temporaryDirectoryPrefix + saltPart + UUID().uuidString
            let directory = base.appendingPathComponent(name, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                return directory
            } catch let error as CocoaError where error.code == .fileWriteNoPermission {
                throw error // permission problems will not go away by retrying
            } catch {
                lastError = error
                if attempt < Self.maxTemporaryDirectoryAttempts - 1 {
                    // Minimal blocking backoff (10-40ms); this is a synchronous API.
                    Thread.sleep(forTimeInterval: Double(attempt + 1) * Self.retryBaseDelay)
                }
            }
        }
        throw lastError ?? CocoaError(.fileWriteUnknown)
    }
    
    /// Generates a stable hash string for deterministic naming
    /// 
    /// Uses CryptoKit's SHA256 when available for cross-platform stability and
    /// cryptographic strength. Otherwise falls back to a DJB2-like hash function
    /// which is more stable than Swift's `String.hash` (which can vary between
    /// Swift versions and process runs).
    /// 
    /// - Parameter input: Input string to hash
    /// - Returns: Hexadecimal hash string (uppercase)
    private static func stableHashString(for input: String) -> String {
        #if canImport(CryptoKit)
        let data = Data(input.utf8)
        let hash = SHA256.hash(data: data)
        return hash.map { String(format: "%02X", $0) }.joined()
        #else
        var hash = 5381
        for char in input.utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(char)
        }
        return String(format: "%016X", UInt64(truncatingIfNeeded: hash))
        #endif
    }
    
    /// Reads file content as UTF-8 string
    /// 
    /// - Parameter url: File URL
    /// - Returns: File content decoded as UTF-8
    /// - Throws: `FileSystemError.failedToReadFromFile` when decoding fails or file is unreadable
    public func content(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard let content = String(data: data, encoding: .utf8) else {
            throw FileSystemError.failedToReadFromFile(url.path)
        }
        return content
    }
    
    /// Lists directory contents (non-recursive)
    /// 
    /// - Parameter url: Directory URL
    /// - Returns: Array of item URLs
    /// - Throws: Foundation errors (e.g., `CocoaError`) from `FileManager` on failure
    public func contentsOfDirectory(at url: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
    }
    
    /// Copies a file from source to destination
    /// 
    /// - Parameters:
    ///   - sourceURL: Source file URL
    ///   - destinationURL: Destination file URL
    /// - Throws: Foundation errors (e.g., `CocoaError`) from `FileManager` on failure
    public func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
    }
    
    // MARK: - PathProviderProtocol
    /// Returns the user's Downloads directory
    /// 
    /// On Linux, this method checks XDG environment variables and configuration files
    /// before falling back to the standard Downloads directory. On macOS and other
    /// platforms, it uses the system's standard Downloads directory.
    public func downloadsDirectory() -> URL {
        #if os(Linux)
        // Try XDG_DOWNLOAD_DIR environment variable first
        if let envPath = ProcessInfo.processInfo.environment["XDG_DOWNLOAD_DIR"], !envPath.isEmpty {
            if let xdgURL = normalizeXDGPath(envPath) {
                return xdgURL
            }
        }
        
        // Try reading from user-dirs.dirs config file
        let configFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("user-dirs.dirs", isDirectory: false)
        
        if let contents = try? String(contentsOf: configFile, encoding: .utf8) {
            for line in contents.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("XDG_DOWNLOAD_DIR=") else { continue }
                
                let valueStart = trimmed.index(trimmed.startIndex, offsetBy: "XDG_DOWNLOAD_DIR=".count)
                var value = trimmed[valueStart...].trimmingCharacters(in: .whitespacesAndNewlines)
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                
                if let xdgURL = normalizeXDGPath(String(value)) {
                    return xdgURL
                }
            }
        }
        #endif
        
        // Fallback to standard system method
        let urls = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)
        return (urls.first ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
    }
    
    #if os(Linux)
    /// Normalizes and expands XDG path strings
    /// 
    /// Expands environment variables in the format $VAR or ${VAR} and tilde (~)
    /// to create a valid absolute path URL.
    private func normalizeXDGPath(_ rawPath: String) -> URL? {
        guard !rawPath.isEmpty else { return nil }
        var path = rawPath
        
        // Expand all environment variables in the format $VAR or ${VAR}
        let environment = ProcessInfo.processInfo.environment
        
        // Pattern for ${VAR} format
        var pattern = #/\$\{([A-Z_][A-Z0-9_]*)\}/#
        while let match = path.firstMatch(of: pattern) {
            let varName = String(match.1)
            if let value = environment[varName] {
                path = path.replacingOccurrences(of: "${\(varName)}", with: value)
            } else {
                // If variable not found, remove it
                path = path.replacingOccurrences(of: "${\(varName)}", with: "")
            }
        }
        
        // Pattern for $VAR format
        pattern = #/\$([A-Z_][A-Z0-9_]*)/#
        while let match = path.firstMatch(of: pattern) {
            let varName = String(match.1)
            if let value = environment[varName] {
                path = path.replacingOccurrences(of: "$\(varName)", with: value)
            } else {
                // If variable not found, remove it
                path = path.replacingOccurrences(of: "$\(varName)", with: "")
            }
        }
        
        // Expand tilde after environment variables (in case ~ was in an env var)
        // Note: Using NSString API for tilde expansion as it's the standard way on Unix systems
        // and is available on both macOS and Linux
        if path.hasPrefix("~") {
            path = (path as NSString).expandingTildeInPath
        }
        
        // Final validation - path must be absolute after expansion
        guard path.hasPrefix("/") else {
            return nil
        }
        
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    #endif
    
    /// Returns the process temporary directory
    public func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
    }
}
