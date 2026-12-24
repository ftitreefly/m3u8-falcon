//
//  CombineTests.swift
//  M3U8FalconTests
//
//  Created by tree_fly on 2025/7/13.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing

@Suite("Combine Tests")
final class CombineTests {

    private var testEnv: TestEnvironment
    private var tempDirectory: URL
    private var fileSystem: FileSystemServiceProtocol
    private var videoSystem: VideoProcessorProtocol
    private var httpSystem: M3U8DownloaderProtocol

    init() throws {
        testEnv = try TestEnvironment.create(
            containerConfig: DIConfiguration.performanceOptimized()
        )
        
        videoSystem = try testEnv.container.resolve(VideoProcessorProtocol.self)
        // Use real network client for downloading test segments from Apple's server
        let realNetworkClient = try testEnv.container.resolve(NetworkClientProtocol.self)
        httpSystem = DefaultM3U8Downloader(
            commandExecutor: NoopCommandExecutor(),
            configuration: testEnv.configuration,
            networkClient: realNetworkClient,
            fileSystem: testEnv.fileSystem
        )
        
        fileSystem = testEnv.fileSystem
        tempDirectory = testEnv.tempDirectory
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    // MARK: - Helper Methods

    /// Download test ts segments from network
    private func downloadTestSegments(count: Int = 3) async throws -> URL? {
        guard await canReachAppleTestServer() else {
            return nil // Return nil to indicate skip
        }
        
        let segmentBaseURL = "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/gear1/"
        let testSegmentURLs = (0..<count).map {
            URL(string: "\(segmentBaseURL)fileSequence\($0).ts")!
        }
        
        let headers = [
            "User-Agent": "M3U8Falcon-Test/1.0",
            "Accept": "*/*"
        ]
        
        let segmentsDirectory = tempDirectory.appendingPathComponent("segments")
        try fileSystem.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)
        
        try await httpSystem.downloadSegments(
            at: testSegmentURLs,
            to: segmentsDirectory,
            headers: headers
        )
        
        let files = try fileSystem.contentsOfDirectory(at: segmentsDirectory)
        #expect(files.count >= count, "Should have downloaded at least \(count) files")
        
        return segmentsDirectory
    }

    /// Check if ffmpeg is available in common locations or PATH
    private func isFFmpegAvailable() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["FFMPEG_PATH"], FileManager.default.isExecutableFile(atPath: explicit) {
            return true
        }
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        if candidates.contains(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return true
        }
        let whichURL = URL(fileURLWithPath: "/usr/bin/which")
        guard FileManager.default.isExecutableFile(atPath: whichURL.path) else { return false }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = whichURL
        process.arguments = ["ffmpeg"]
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !out.isEmpty && FileManager.default.isExecutableFile(atPath: out)
        } catch {
            return false
        }
    }

    /// Quick reachability check for Apple's public test server
    private func canReachAppleTestServer(timeoutSeconds: TimeInterval = 5) async -> Bool {
        guard let url = URL(string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/gear1/fileSequence0.ts") else {
            return false
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        do {
            _ = try await session.data(for: request)
            return true
        } catch {
            return false
        }
    }

    /// Common helper to run a combine test for N segments
    private func runCombineTest(segmentsCount: Int, outputName: String) async throws {
        guard isFFmpegAvailable() else {
            return // Skip test if FFmpeg is not available
        }
        guard let segmentsDirectory = try await downloadTestSegments(count: segmentsCount) else {
            return // Skip test if network is not available
        }
        let outputFile = tempDirectory.appendingPathComponent(outputName)
        try await videoSystem.combineSegments(in: segmentsDirectory, outputFile: outputFile)
        #expect(FileManager.default.fileExists(atPath: outputFile.path), "Combined output file should exist")
        let attributes = try FileManager.default.attributesOfItem(atPath: outputFile.path)
        let fileSize = attributes[.size] as? UInt64 ?? 0
        #expect(fileSize > 0, "Output file size should be greater than 0")
    }

    // MARK: - DefaultVideoProcessor Tests

    /// Test DefaultVideoProcessor basic functionality
    @Test("DefaultVideoProcessor basic functionality")
    func defaultVideoProcessorBasicFunctionality() async throws {
        // Verify VideoProcessor is DefaultVideoProcessor type
        guard videoSystem is DefaultVideoProcessor else {
            Issue.record("VideoProcessor should be DefaultVideoProcessor type")
            return
        }

        // DefaultVideoProcessor basic functionality verification passed
    }

    /// Test video segment combination functionality with 1 segment
    @Test("Combine single segment")
    func combineSingleSegment() async throws {
        try await runCombineTest(segmentsCount: 1, outputName: "combined_single.mp4")
    }

    /// Test video segment combination functionality with 3 segments
    @Test("Combine three segments")
    func combineThreeSegments() async throws {
        try await runCombineTest(segmentsCount: 3, outputName: "combined_three.mp4")
    }

    /// Test that explicit playlist order overrides filename sort in the concat list
    @Test("Combine preserves playlist order over filename sort")
    func combinePreservesPlaylistOrder() async throws {
        guard isFFmpegAvailable() else { return }

        let segmentsDirectory = tempDirectory.appendingPathComponent("ordered_segments")
        try fileSystem.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)

        // Filename sort would place a-part.ts before z-part.ts; playlist order is reversed.
        let segmentData = M3U8TestFixtures.mediaSegments[M3U8TestFixtures.segment0URL]!
        try segmentData.write(to: segmentsDirectory.appendingPathComponent("z-part.ts"))
        try segmentData.write(to: segmentsDirectory.appendingPathComponent("a-part.ts"))

        let outputFile = tempDirectory.appendingPathComponent("ordered_output.mp4")
        let concatFile = segmentsDirectory.appendingPathComponent(Constants.FileNames.fileList)

        do {
            try await videoSystem.combineSegments(
                in: segmentsDirectory,
                outputFile: outputFile,
                segmentOrder: ["z-part.ts", "a-part.ts"]
            )
        } catch is ProcessingError {
            // Fixture bytes are not valid MPEG-TS; concat list is written before FFmpeg runs.
        }

        #expect(fileSystem.fileExists(at: concatFile), "FFmpeg concat list should be created")

        let concatContent = try String(contentsOf: concatFile, encoding: .utf8)
        guard let zRange = concatContent.range(of: "z-part.ts"),
              let aRange = concatContent.range(of: "a-part.ts") else {
            Issue.record("Concat list should reference both segment files")
            return
        }
        #expect(zRange.lowerBound < aRange.lowerBound, "Playlist order should place z-part before a-part")
    }

    /// Test that default combine mode (no segmentOrder) scans only .ts/.m4s files and rejects extensionless directories
    @Test("Default combine mode scans only .ts/.m4s files and rejects extensionless-only directories")
    func defaultCombineModeScansOnlyTSFiles() async throws {
        let segmentsDirectory = tempDirectory.appendingPathComponent("extensionless_only")
        try fileSystem.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)

        let segmentData = M3U8TestFixtures.mediaSegments[M3U8TestFixtures.segment0URL]!
        try segmentData.write(to: segmentsDirectory.appendingPathComponent("3476b235b6814f2ca9b155b4b8606fe7"))
        try segmentData.write(to: segmentsDirectory.appendingPathComponent("00bc7d8a24154bedbef8bb2bcd321b27"))

        let outputFile = segmentsDirectory.appendingPathComponent("combined_noext.mp4")
        let processor = DefaultVideoProcessor(
            commandExecutor: NoopCommandExecutor(),
            configuration: DIConfiguration(ffmpegPath: "/fake/ffmpeg"),
            fileSystem: fileSystem
        )

        do {
            try await processor.combineSegments(in: segmentsDirectory, outputFile: outputFile)
            Issue.record("Default combine mode (segmentOrder == nil) should reject extensionless files")
        } catch let error as ProcessingError {
            #expect(error.code == 4008)
        }
    }

    /// End-to-end test with real FFmpeg for extensionless, non-numbered UUID segments (and trailing #EXTINF)
    @Test("End-to-end download and FFmpeg combine for extensionless non-numbered UUID playlist")
    func endToEndExtensionlessUUIDPlaylistWithFFmpeg() async throws {
        guard let ffmpegPath = testEnv.configuration.ffmpegPath,
              FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            return
        }

        // Generate 2 real MPEG-TS segments using FFmpeg
        let genDir = tempDirectory.appendingPathComponent("generated_ts")
        try fileSystem.createDirectory(at: genDir, withIntermediateDirectories: true)
        let executor = try testEnv.container.resolve(CommandExecutorProtocol.self)
        let genResult = try await executor.executeWithResult(
            command: ffmpegPath,
            arguments: [
                "-hide_banner", "-nostdin", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "testsrc=duration=2:size=160x120:rate=15",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-c:v", "libx264", "-g", "15", "-pix_fmt", "yuv420p",
                "-c:a", "aac",
                "-f", "segment", "-segment_time", "1",
                genDir.appendingPathComponent("seg_%d.ts").path
            ],
            workingDirectory: genDir.path
        )
        guard genResult.isSuccess,
              let seg0 = try? Data(contentsOf: genDir.appendingPathComponent("seg_0.ts")),
              let seg1 = try? Data(contentsOf: genDir.appendingPathComponent("seg_1.ts")) else {
            return
        }

        let network = MockNetworkClient()
        let url0 = "https://uuid.example.test/media/3476b235b6814f2ca9b155b4b8606fe7"
        let url1 = "https://uuid.example.test/media/00bc7d8a24154bedbef8bb2bcd321b27"
        let playlistURL = URL(string: "https://uuid.example.test/vod.m3u8")!
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXT-X-ALLOW-CACHE:YES
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-VERSION:3
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:1.000,
        \(url0)
        #EXTINF:1.000,
        \(url1)
        #EXTINF:1.000,
        """
        network.registerSuccess(url: playlistURL, data: Data(playlist.utf8))
        network.registerSuccess(url: URL(string: url0)!, data: seg0)
        network.registerSuccess(url: URL(string: url1)!, data: seg1)

        let outDir = tempDirectory.appendingPathComponent("e2e_out")
        try fileSystem.createDirectory(at: outDir, withIntermediateDirectories: true)

        let manager = DefaultTaskManager(
            downloader: DefaultM3U8Downloader(
                commandExecutor: NoopCommandExecutor(),
                configuration: testEnv.configuration,
                networkClient: network,
                fileSystem: fileSystem
            ),
            parser: DefaultM3U8ParserService(),
            processor: videoSystem,
            fileSystem: fileSystem,
            configuration: testEnv.configuration,
            maxConcurrentTasks: 2,
            networkClient: network,
            logger: LoggerAdapter()
        )

        try await manager.createTask(TaskRequest(
            url: playlistURL,
            savedDirectory: outDir,
            fileName: "combined-uuid",
            method: .web,
            mode: .sequential
        ))

        let finalMP4 = outDir.appendingPathComponent("combined-uuid.mp4")
        #expect(fileSystem.fileExists(at: finalMP4), "Combined MP4 should exist")
        let size = (try FileManager.default.attributesOfItem(atPath: finalMP4.path)[.size] as? UInt64) ?? 0
        #expect(size > 0, "Combined MP4 should be non-empty")
    }

    /// End-to-end test with real FFmpeg for 58-byte 1x1 BMP disguised MPEG-TS segments (ibyteimg.com style)
    @Test("Mode 3 (.smart) strips 1x1 BMP headers and combines disguised MPEG-TS segments with real FFmpeg")
    func endToEndBMPDisguisedSegmentsWithSmartMode() async throws {
        guard let ffmpegPath = testEnv.configuration.ffmpegPath,
              FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            return
        }

        // Generate 2 real MPEG-TS segments using FFmpeg
        let genDir = tempDirectory.appendingPathComponent("bmp_disguised_gen")
        try fileSystem.createDirectory(at: genDir, withIntermediateDirectories: true)
        let executor = try testEnv.container.resolve(CommandExecutorProtocol.self)
        let genResult = try await executor.executeWithResult(
            command: ffmpegPath,
            arguments: [
                "-hide_banner", "-nostdin", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "testsrc=duration=2:size=160x120:rate=15",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-c:v", "libx264", "-g", "15", "-pix_fmt", "yuv420p",
                "-c:a", "aac",
                "-f", "segment", "-segment_time", "1",
                genDir.appendingPathComponent("seg_%d.ts").path
            ],
            workingDirectory: genDir.path
        )
        guard genResult.isSuccess,
              let clean0 = try? Data(contentsOf: genDir.appendingPathComponent("seg_0.ts")),
              let clean1 = try? Data(contentsOf: genDir.appendingPathComponent("seg_1.ts")) else {
            return
        }

        // Exact 58-byte (0x3A) 1x1 24-bit BMP header observed on ibyteimg.com segments
        let bmp1x1Header = Data(hexString:
            "424d3a00000000000000360000002800" +
            "00000100000001000000010018000000" +
            "000004000000130b0000130b00000000" +
            "00000000000000000000"
        )!
        #expect(bmp1x1Header.count == 58)

        let disguised0 = bmp1x1Header + clean0
        let disguised1 = bmp1x1Header + clean1

        let network = MockNetworkClient()
        let url0 = "https://uuid.example.test/media/3476b235b6814f2ca9b155b4b8606fe7"
        let url1 = "https://uuid.example.test/media/00bc7d8a24154bedbef8bb2bcd321b27"
        let playlistURL = URL(string: "https://uuid.example.test/bmp_vod.m3u8")!
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-VERSION:3
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:1.000,
        \(url0)
        #EXTINF:1.000,
        \(url1)
        #EXT-X-ENDLIST
        """
        network.registerSuccess(url: playlistURL, data: Data(playlist.utf8))
        network.registerSuccess(url: URL(string: url0)!, data: disguised0)
        network.registerSuccess(url: URL(string: url1)!, data: disguised1)

        let outDir = tempDirectory.appendingPathComponent("bmp_out")
        try fileSystem.createDirectory(at: outDir, withIntermediateDirectories: true)

        let manager = DefaultTaskManager(
            downloader: DefaultM3U8Downloader(
                commandExecutor: NoopCommandExecutor(),
                configuration: testEnv.configuration,
                networkClient: network,
                fileSystem: fileSystem
            ),
            parser: DefaultM3U8ParserService(),
            processor: videoSystem,
            fileSystem: fileSystem,
            configuration: testEnv.configuration,
            maxConcurrentTasks: 2,
            networkClient: network,
            logger: LoggerAdapter()
        )

        // Mode 2 (.sequential) does not strip BMP header, so FFmpeg probes bmp and fails with 4016 suggesting --mode 3
        do {
            try await manager.createTask(TaskRequest(
                url: playlistURL,
                savedDirectory: outDir,
                fileName: "mode2-bmp-fail",
                method: .web,
                mode: .sequential
            ))
            Issue.record("Expected Mode 2 without BMP stripping to fail in FFmpeg MP4 muxer")
        } catch let error as ProcessingError {
            #expect(error.code == 4016)
            #expect(error.recoverySuggestion?.contains("--mode 3") == true)
        }

        // Mode 3 (.smart) strips the 58-byte BMP headers and remuxes cleanly into MP4
        try await manager.createTask(TaskRequest(
            url: playlistURL,
            savedDirectory: outDir,
            fileName: "mode3-bmp-ok",
            method: .web,
            mode: .smart
        ))

        let finalMP4 = outDir.appendingPathComponent("mode3-bmp-ok.mp4")
        #expect(fileSystem.fileExists(at: finalMP4), "Mode 3 combined MP4 should exist")
        let size = (try FileManager.default.attributesOfItem(atPath: finalMP4.path)[.size] as? UInt64) ?? 0
        #expect(size > 1000, "Mode 3 combined MP4 should contain remuxed video+audio data")

        // Combo 3d (.transcode) strips BMP headers and forces H.264/AAC re-encoding end to end
        try await manager.createTask(TaskRequest(
            url: playlistURL,
            savedDirectory: outDir,
            fileName: "mode3d-transcode-ok",
            method: .web,
            mode: .transcode
        ))
        let transcodedMP4 = outDir.appendingPathComponent("mode3d-transcode-ok.mp4")
        #expect(fileSystem.fileExists(at: transcodedMP4), "Mode 3d transcoded MP4 should exist")
        let transcodedSize = (try FileManager.default.attributesOfItem(atPath: transcodedMP4.path)[.size] as? UInt64) ?? 0
        #expect(transcodedSize > 1000, "Mode 3d transcoded MP4 should contain encoded video+audio data")
    }

    /// Test error handling with empty directory
    @Test("Error handling with empty directory")
    func errorHandlingEmptyDirectory() async throws {
        // Test handling of empty directory
        let emptyDirectory = tempDirectory.appendingPathComponent("empty_segments")
        try FileManager.default.createDirectory(at: emptyDirectory, withIntermediateDirectories: true)
        
        let outputFile = tempDirectory.appendingPathComponent("error_output.mp4")

        do {
            try await videoSystem.combineSegments(in: emptyDirectory, outputFile: outputFile)
            Issue.record("Should throw error because directory is empty")
        } catch {
            // Error handling test passed
            #expect(error is ProcessingError, "Should throw ProcessingError type error")
        }
    }

    /// Test error handling with non-existent directory
    @Test("Error handling with non-existent directory")
    func errorHandlingNonExistentDirectory() async throws {
        // Test handling of non-existent directory
        let nonExistentDirectory = tempDirectory.appendingPathComponent("non_existent_segments")
        let outputFile = tempDirectory.appendingPathComponent("error_output2.mp4")

        do {
            try await videoSystem.combineSegments(in: nonExistentDirectory, outputFile: outputFile)
            Issue.record("Should throw error because directory does not exist")
        } catch {
            // Error handling test passed
            // The error could be various types depending on the implementation
            // Just verify that an error was thrown
        }
    }
}
