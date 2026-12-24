//
//  NetworkError.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/7/13.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Network Error

/// Network and download related errors
/// 
/// ## Error Codes
/// - 1001: Connection failed
/// - 1002: Invalid URL
/// - 1003: Request timeout
/// - 1004: Server error (5xx)
/// - 1005: Client error (4xx)
/// - 1006: Invalid/unsupported response
/// - 1007: Unknown network error
public struct NetworkError: M3U8FalconError {
    public let domain = "M3U8Falcon.Network"
    public let code: Int
    public let underlyingError: Error?
    public let message: String
    public let url: URL?
    /// HTTP status code, when the error comes from an HTTP response
    public var statusCode: Int? = nil
    /// Server-requested delay before retrying (from `Retry-After`), in seconds
    public var retryAfter: TimeInterval? = nil
    
    /// Whether this is an HTTP status that is worth retrying even though it is a 4xx:
    /// 408 Request Timeout and 429 Too Many Requests.
    public var isRetryableClientError: Bool {
        code == 1005 && (statusCode == 408 || statusCode == 429)
    }
    
    public var recoverySuggestion: String? {
        switch code {
        case 1001: return "Check your internet connection and try again."
        case 1002: return "Verify the URL is correct and accessible."
        case 1003: return "The request timed out. Try again with a longer timeout or check your connection."
        case 1004: return "The server is experiencing issues. This will be retried automatically."
        case 1005: return "The request was invalid. Please check the URL and parameters."
        case 1006: return "Received an invalid response from the server."
        case 1007: return "An unknown network error occurred."
        default: return "Check network settings and retry the operation."
        }
    }
    
    public var userInfo: [String: Any] {
        var info: [String: Any] = ["message": message]
        if let url = url { info["url"] = url.absoluteString }
        if let underlying = underlyingError { info["underlyingError"] = underlying }
        return info
    }
    
    public var errorDescription: String? {
        return message
    }
    
    public var failureReason: String? {
        return underlyingError?.localizedDescription
    }
    
    // MARK: - Common factory methods
    /// Connection failed for URL
    public static func connectionFailed(_ url: URL, underlying: Error) -> NetworkError {
        NetworkError(
            code: 1001,
            underlyingError: underlying,
            message: "Failed to connect to \(url.host ?? "server")",
            url: url
        )
    }
    
    /// Invalid URL string
    public static func invalidURL(_ urlString: String) -> NetworkError {
        NetworkError(
            code: 1002,
            underlyingError: nil,
            message: "Invalid URL: \(urlString)",
            url: nil
        )
    }
    
    /// Request timeout
    public static func timeout(_ url: URL) -> NetworkError {
        NetworkError(
            code: 1003,
            underlyingError: nil,
            message: "Request timeout for \(url.absoluteString)",
            url: url
        )
    }
    
    /// HTTP server error (5xx) for URL with status code
    /// 
    /// Note: If statusCode is not in the 5xx range, this will return an error
    /// with code 1006 (invalid response) instead of 1004 (server error).
    public static func serverError(_ url: URL, statusCode: Int, retryAfter: TimeInterval? = nil) -> NetworkError {
        let code = (statusCode >= 500 && statusCode < 600) ? 1004 : 1006
        let message = (statusCode >= 500 && statusCode < 600)
            ? "Server error \(statusCode) for \(url.absoluteString)"
            : "Invalid response \(statusCode) for \(url.absoluteString)"
        return NetworkError(
            code: code,
            underlyingError: nil,
            message: message,
            url: url,
            statusCode: statusCode,
            retryAfter: retryAfter
        )
    }
    
    /// HTTP client error (4xx) for URL with status code
    public static func clientError(_ url: URL, statusCode: Int, retryAfter: TimeInterval? = nil) -> NetworkError {
        NetworkError(
            code: 1005,
            underlyingError: nil,
            message: "Client error \(statusCode) for \(url.absoluteString)",
            url: url,
            statusCode: statusCode,
            retryAfter: retryAfter
        )
    }
    
    /// Invalid or unsupported response
    public static func invalidResponse(_ url: URL) -> NetworkError {
        NetworkError(
            code: 1006,
            underlyingError: nil,
            message: "Invalid response from \(url.absoluteString)",
            url: url
        )
    }
    
    /// Unknown network error
    public static func unknownError() -> NetworkError {
        NetworkError(
            code: 1007,
            underlyingError: nil,
            message: "Unknown network error occurred",
            url: nil
        )
    }

    /// Validates that an HTTP response indicates success (status 200–299).
    ///
    /// - Parameters:
    ///   - response: The URL response to validate
    ///   - url: The request URL used for error context
    /// - Throws: `NetworkError` when the response is missing, non-HTTP, or not successful
    public static func validateHTTPResponse(_ response: URLResponse, url: URL) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw invalidResponse(url)
        }

        let retryAfter = parseRetryAfter(httpResponse.value(forHTTPHeaderField: "Retry-After"))
        switch httpResponse.statusCode {
        case 200...299:
            return
        case 400...499:
            throw clientError(url, statusCode: httpResponse.statusCode, retryAfter: retryAfter)
        case 500...599:
            throw serverError(url, statusCode: httpResponse.statusCode, retryAfter: retryAfter)
        default:
            throw invalidResponse(url)
        }
    }

    /// Parses a `Retry-After` header value: either delay-seconds or an HTTP-date.
    /// - Returns: The delay in seconds (never negative), or `nil` if absent/unparseable
    static func parseRetryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(value) {
            return max(0, seconds)
        }
        guard let date = parseIMFFixdate(value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    /// Parses an RFC 9110 IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`).
    ///
    /// Implemented without `DateFormatter`/`Locale`: the format is fixed and
    /// locale-independent, and first-time ICU locale initialization is not
    /// thread-safe in some Linux Foundation releases.
    static func parseIMFFixdate(_ value: String) -> Date? {
        let parts = value.split(separator: " ")
        guard parts.count == 6, parts[5] == "GMT" else { return nil }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                      "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let time = parts[4].split(separator: ":")
        guard let day = Int(parts[1]), (1...31).contains(day),
              let monthIndex = months.firstIndex(of: String(parts[2])),
              let year = Int(parts[3]), year >= 1970,
              time.count == 3,
              let hour = Int(time[0]), let minute = Int(time[1]), let second = Int(time[2]),
              (0..<24).contains(hour), (0..<60).contains(minute), (0...60).contains(second) else {
            return nil
        }
        // Days since 1970-01-01 (proleptic Gregorian), Howard Hinnant's days_from_civil
        let month = monthIndex + 1
        let adjustedYear = month <= 2 ? year - 1 : year
        let era = adjustedYear / 400
        let yearOfEra = adjustedYear - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
