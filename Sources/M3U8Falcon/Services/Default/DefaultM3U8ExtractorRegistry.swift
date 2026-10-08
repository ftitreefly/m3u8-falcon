//
//  DefaultM3U8ExtractorRegistry.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/1/27.
//

import Foundation

/// Default implementation of M3U8 extractor registry
/// 
/// This class manages multiple M3U8 link extractors and routes requests
/// to the appropriate extractor based on the target URL domain.
/// 
/// ## Features
/// - Automatic extractor registration and management
/// - Domain-based routing to appropriate extractors
/// - Fallback to default extractor when no specific extractor is found
/// - Support for multiple extractors per domain
/// - Extractor information and status tracking
/// 
/// ## Usage Example
/// ```swift
/// let registry = DefaultM3U8ExtractorRegistry()
/// 
/// // Register specific extractors
/// registry.registerExtractor(YouTubeExtractor())
/// registry.registerExtractor(VimeoExtractor())
/// 
/// // Extract links (automatically routes to appropriate extractor)
/// let links = try await registry.extractM3U8Links(
///     from: URL(string: "https://youtube.com/watch?v=123")!,
///     options: LinkExtractionOptions.default
/// )
/// ```
public final class DefaultM3U8ExtractorRegistry: M3U8ExtractorRegistryProtocol, @unchecked Sendable {
    
    /// A single extractor registration record
    private struct Registration {
        let domain: String // e.g. "youtube.com" or "*"
        let priority: Int // higher wins
        let extractor: M3U8LinkExtractorProtocol
        let info: ExtractorInfo
    }
    
    /// Registered extractors bucketed by domain
    private var registrations: [String: [Registration]] = [:]
    
    /// Default extractor for fallback
    private let defaultExtractor: M3U8LinkExtractorProtocol
    
    /// Logger for diagnostic output
    private let logger: LoggerProtocol
    
    /// Extractor metadata for tracking (flattened view)
    private var extractorMetadata: [String: ExtractorInfo] = [:]
    
    /// Guards `registrations` and `extractorMetadata`. The registry is shared across
    /// tasks (it is `Sendable`), so every access to mutable state goes through `locked`.
    /// The lock is never held across an `await`.
    private let lock = NSLock()
    
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
    
    /// Initializes a new extractor registry
    /// 
    /// - Parameters:
    ///   - defaultExtractor: Default extractor to use when no specific extractor is found (defaults to creating a DefaultM3U8LinkExtractor with default dependencies)
    ///   - logger: Logger instance for diagnostic output (defaults to LoggerAdapter)
    ///   - configuration: Optional configuration to use. If nil, uses `.performanceOptimized()` as fallback.
    ///     To use the configuration from DI container, use `create()` static method instead.
    
    public init(
        defaultExtractor: M3U8LinkExtractorProtocol? = nil,
        logger: LoggerProtocol = LoggerAdapter(),
        configuration: DIConfiguration? = nil
    ) {
        if let extractor = defaultExtractor {
            self.defaultExtractor = extractor
        } else {
            // Create default extractor with default dependencies
            let fileSystem = DefaultFileSystemService()
            let config = configuration ?? .performanceOptimized()
            let networkClient = DefaultNetworkClient(
                configuration: config,
                fileSystem: fileSystem
            )
            self.defaultExtractor = DefaultM3U8LinkExtractor(networkClient: networkClient)
        }
        self.logger = logger
        
        // Register the default extractor
        registerDefaultExtractor()
    }
    
    /// Creates a new extractor registry using configuration from the DI container
    /// 
    /// This static method resolves the configuration from `GlobalDependencies.shared`
    /// that was set during `M3U8Falcon.initialize()`. If the container is not configured,
    /// falls back to `.performanceOptimized()`.
    /// 
    /// - Parameters:
    ///   - defaultExtractor: Optional default extractor. If nil, creates one using DI configuration
    ///   - logger: Logger instance for diagnostic output (defaults to LoggerAdapter)
    /// 
    /// - Returns: A new `DefaultM3U8ExtractorRegistry` instance
    /// 
    /// ## Usage Example
    /// ```swift
    /// // After M3U8Falcon.initialize() has been called
    /// let registry = await DefaultM3U8ExtractorRegistry.create()
    /// ```
    public static func create(
        defaultExtractor: M3U8LinkExtractorProtocol? = nil,
        logger: LoggerProtocol = LoggerAdapter()
    ) async -> DefaultM3U8ExtractorRegistry {
        let configuration: DIConfiguration
        if await GlobalDependencies.shared.isConfigured() {
            // Try to resolve configuration from DI container
            configuration = (try? await GlobalDependencies.shared.resolve(DIConfiguration.self)) ?? .performanceOptimized()
        } else {
            // Fallback if container is not configured
            configuration = .performanceOptimized()
        }
        
        return DefaultM3U8ExtractorRegistry(
            defaultExtractor: defaultExtractor,
            logger: logger,
            configuration: configuration
        )
    }
    
    /// Registers a new link extractor
    /// 
    /// This method registers an extractor and maps it to its supported domains.
    /// If multiple extractors support the same domain, the one with higher priority
    /// will be used. If priorities are equal, the last registered one will be used.
    /// 
    /// - Parameter extractor: The extractor to register (default priority: 100)
    public func registerExtractor(_ extractor: M3U8LinkExtractorProtocol) {
        // Default priority for basic registration
        registerExtractor(extractor, priority: 100)
    }
    
    /// Registers a new extractor with a specific priority (higher wins).
    /// 
    /// Not part of the protocol to keep API surface minimal; provided as
    /// an extension API for advanced scenarios.
    public func registerExtractor(_ extractor: M3U8LinkExtractorProtocol, priority: Int) {
        let domains = extractor.getSupportedDomains()
        let name = String(describing: type(of: extractor))
        
        let extractorInfo = extractor.getExtractorInfo()
        let targetDomains = domains.isEmpty ? ["*"] : domains.map(Self.normalizedDomain)
        locked {
            for domain in targetDomains {
                let reg = Registration(domain: domain, priority: priority, extractor: extractor, info: extractorInfo)
                registrations[domain, default: []].append(reg)
                extractorMetadata["\(extractorInfo.name)@\(domain)#\(priority)"] = extractorInfo
            }
        }
        
        logger.debug("Registered extractor: \(name) priority=\(priority) for domains: \(domains.isEmpty ? ["*"] : domains)", category: .extraction)
    }
    
    /// Extracts M3U8 links using the appropriate registered extractor
    /// 
    /// This method automatically selects the appropriate extractor based on
    /// the URL domain and delegates the extraction to it. If no specific
    /// extractor is found, it falls back to the default extractor.
    /// 
    /// - Parameters:
    ///   - url: The URL of the web page to analyze
    ///   - options: Configuration options for the extraction process
    /// 
    /// - Returns: Array of found M3U8 links with metadata
    /// 
    /// - Throws: 
    ///   - `ProcessingError` if no suitable extractor is found
    ///   - Various errors from the selected extractor
    public func extractM3U8Links(from url: URL, options: LinkExtractionOptions) async throws -> [M3U8Link] {
        guard let host = url.host else {
            throw ProcessingError.invalidURL(url.absoluteString)
        }
        
        // Collect candidate registrations by matching domain rules
        let candidates = locked { candidateRegistrations(forHost: host.lowercased()) }
        
        // Ensure the default extractor is always considered at lowest priority
        let defaultInfo = defaultExtractor.getExtractorInfo()
        let allCandidates: [Registration] = candidates.isEmpty ? [Registration(domain: "*", priority: Int.min, extractor: defaultExtractor, info: defaultInfo)] : candidates
        
        // Sort by priority (desc), then more specific domain first (longer string)
        let sorted = allCandidates.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.domain.count > rhs.domain.count
        }
        
        logger.debug("Extractor candidates for host \(host): \(sorted.map { "\($0.info.name)@\($0.domain)#\($0.priority)" }.joined(separator: ", "))", category: .extraction)
        
        // Run candidates concurrently, merge all successful results
        var collected: [[M3U8Link]] = []
        var failures: [Error] = []
        
        await withTaskGroup(of: Result<[M3U8Link], Error>.self) { group in
            for reg in sorted {
                group.addTask {
                    do {
                        let links = try await reg.extractor.extractM3U8Links(from: url, options: options)
                        return .success(links)
                    } catch {
                        return .failure(error)
                    }
                }
            }
            
            for await result in group {
                switch result {
                case .success(let links):
                    if !links.isEmpty { collected.append(links) }
                case .failure(let error):
                    failures.append(error)
                }
            }
        }
        
        let merged = mergeAndSort(linksArrays: collected)
        if !merged.isEmpty { return merged }
        
        // If everything failed or produced nothing, fall back to the default extractor,
        // unless it already ran as one of the candidates (avoids fetching the page twice).
        let defaultAlreadyRan = sorted.contains { $0.domain == "*" && $0.priority == Int.min }
        if !defaultAlreadyRan {
            do {
                let fallback = try await defaultExtractor.extractM3U8Links(from: url, options: options)
                let deduped = mergeAndSort(linksArrays: [fallback])
                if !deduped.isEmpty { return deduped }
            } catch {
                failures.append(error)
            }
        }
        
        // Return an aggregated error
        throw ProcessingError.noM3U8LinksFound(url.absoluteString)
    }
    
    /// Gets a list of all registered extractors
    /// 
    /// This method returns information about all registered extractors,
    /// useful for debugging and monitoring purposes.
    /// 
    /// - Returns: Array of extractor information
    public func getRegisteredExtractors() -> [ExtractorInfo] {
        locked { Array(extractorMetadata.values) }
    }
    
    // MARK: - Private Methods
    
    /// Registers the default extractor
    private func registerDefaultExtractor() {
        let info = defaultExtractor.getExtractorInfo()
        let reg = Registration(domain: "*", priority: Int.min, extractor: defaultExtractor, info: info)
        locked {
            registrations["*", default: []].append(reg)
            extractorMetadata["Default@*#\(Int.min)"] = info
        }
    }
    
    /// Finds candidate extractor registrations for a host
    /// 
    /// The result is a deduplicated list of registrations that match the host
    /// by exact domain, suffix domain (subdomain), or wildcard.
    /// 
    /// - Parameter host: The host to evaluate
    /// - Returns: Matching registrations (not sorted)
    private func candidateRegistrations(forHost host: String) -> [Registration] {
        var result: [Registration] = []
        
        // Exact domain
        if let regs = registrations[host] { result.append(contentsOf: regs) }
        
        // Subdomain matches on a label boundary: sub.domain.com matches domain.com,
        // but evildomain.com does not
        for (domain, regs) in registrations where domain != "*" && domain != host && host.hasSuffix("." + domain) {
            result.append(contentsOf: regs)
        }
        
        // Wildcard
        if let wildcard = registrations["*"] { result.append(contentsOf: wildcard) }
        
        // Deduplicate same extractor instance-domain by keeping highest priority
        var seen: [String: Registration] = [:]
        for reg in result {
            let key = "\(reg.info.name)@\(reg.domain)"
            if let existing = seen[key] {
                if reg.priority > existing.priority { seen[key] = reg }
            } else {
                seen[key] = reg
            }
        }
        return Array(seen.values)
    }
    
    private func mergeAndSort(linksArrays: [[M3U8Link]]) -> [M3U8Link] {
        var unique: [String: M3U8Link] = [:]
        for arr in linksArrays {
            for link in arr {
                let key = link.url.absoluteString
                if let existing = unique[key] {
                    // Keep the higher confidence link
                    if link.confidence > existing.confidence { unique[key] = link }
                } else {
                    unique[key] = link
                }
            }
        }
        return Array(unique.values).sorted { $0.confidence > $1.confidence }
    }
}

// MARK: - Convenience Extensions

extension DefaultM3U8ExtractorRegistry {
    
    /// Registers multiple extractors at once
    /// 
    /// This convenience method allows registering multiple extractors
    /// in a single call.
    /// 
    /// - Parameter extractors: Array of extractors to register
    public func registerExtractors(_ extractors: [M3U8LinkExtractorProtocol]) {
        for extractor in extractors {
            registerExtractor(extractor)
        }
    }
    
    /// Unregisters an extractor for a specific domain
    /// 
    /// This method removes an extractor from the registry for the specified domain.
    /// 
    /// - Parameter domain: The domain to unregister the extractor from
    public func unregisterExtractor(for domain: String) {
        let domain = Self.normalizedDomain(domain)
        locked {
            registrations.removeValue(forKey: domain)
            // Remove metadata entries that reference this domain
            extractorMetadata = extractorMetadata.filter { key, _ in
                !key.contains("@\(domain)#")
            }
        }
        logger.debug("Unregistered extractors for domain: \(domain)", category: .extraction)
    }
    
    /// Checks if an extractor is registered for a domain
    /// 
    /// - Parameter domain: The domain to check
    /// 
    /// - Returns: `true` if an extractor is registered for the domain, `false` otherwise
    public func hasExtractor(for domain: String) -> Bool {
        locked { !(registrations[Self.normalizedDomain(domain)] ?? []).isEmpty }
    }
    
    /// Gets the extractor for a specific domain
    /// 
    /// - Parameter domain: The domain to get the extractor for
    /// 
    /// - Returns: The extractor for the domain, or `nil` if not found
    public func getExtractor(for domain: String) -> M3U8LinkExtractorProtocol? {
        locked {
            registrations[Self.normalizedDomain(domain)]?
                .max(by: { $0.priority < $1.priority })?.extractor
        }
    }
    
    /// Host names are case-insensitive; a leading "." is tolerated.
    static func normalizedDomain(_ domain: String) -> String {
        let lowered = domain.lowercased()
        return lowered.hasPrefix(".") ? String(lowered.dropFirst()) : lowered
    }
}
