# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.4.0] - 2026-12-24

### Added
- **Task Handles**: `TaskManagerProtocol.startTask(_:)` / `M3U8Falcon.startDownload(...)` return a `DownloadTaskHandle` (UUID `id`, `events` stream, `result()`, `cancel()`). A default implementation is provided for custom task managers.
- **In-Process AES-128 Decryption**: Segments are decrypted right after download (CommonCrypto on Apple platforms, a portable table-based implementation elsewhere). Keys are fetched once each with the configured headers and retry policy; key rotation, `METHOD=NONE`, `KEYFORMAT` selection and media-sequence IVs follow RFC 8216. 16-byte keys and 32-character hex keys are accepted.
- **HTTP Headers for All Requests**: `DIConfiguration.addingHeaders(_:)` and CLI `-H/--header "Name: value"` (repeatable), e.g. for sites that require a Referer or Cookie for keys.
- New errors: `unsupportedEncryption` (4020), `invalidDecryptionKey` (4021), `decryptionFailed` (4022).
- `TaskHandleTests`, `AESTests` (NIST SP 800-38A and OpenSSL vectors) and `EncryptionTests` suites.
- **`DownloadEvent` Reporting**: Progress (`DownloadProgress` with extrapolated total size and ETA), variant selection, "combining", warnings and the final `DownloadSummary` are delivered to `M3U8Falcon.download(..., onEvent:)` / `TaskRequest(eventHandler:)`.
- **`Logger.setOutputHandler(_:)`**: Route log lines into your own logging system (or a test buffer) instead of stderr.
- `EventsAndLoggingTests` and CLI `ConsoleEventPrinterTests` suites.
- **`DIConfiguration.processTimeout`**: Maximum run time of one FFmpeg invocation (default 3600 s, `nil` = unlimited); `DefaultCommandExecutor(timeout:)`.
- `ProcessLifecycleTests`, `NetworkPolicyTests` and `RegistryAndEncodingTests` suites.
- **Master Playlist Support**: Master playlists are detected automatically; the highest-bandwidth variant is downloaded by default (`--quality lowest` / `DownloadQuality.lowest` picks the lowest). Variant URLs resolve relative to the master playlist, for both web and local sources. Separate audio renditions (`EXT-X-MEDIA` with `URI`) are downloaded and muxed with the selected video.
- **Pipeline Modes**: `DownloadMode` orthogonally composes download strategies `1|2|3` (`original`, `sequential`, `sanitized` disguised BMP/PNG/GIF header stripping) with FFmpeg combine strategies `a|b|c|d` (`natural`, `playlist`, `smart` remux + fallback, `transcode`) via `-m/--mode` and `TaskRequest.mode` (presets `1` = `1a`, `2` = `2b`, `3` = `3c`, `transcode` = `3d`). `--keep-temp` / `keepTempFiles` retains the working directory (`master_file.m3u8`, `local_file.m3u8`, `local_file_reformatted.m3u8`, `decryption_key.key`, `file_list.txt`, segments) and reports its path in `DownloadSummary.tempDirectoryURL`.
- **HLS Layout Tags**: `#EXT-X-MAP` initialization sections (including single-file implicit `BYTERANGE` and unencrypted `MAP` preceding encrypted segments) and `#EXT-X-BYTERANGE` sub-ranges are downloaded; shared byte-range resources are fetched once.
- **`quality` Parameter**: `M3U8Falcon.download(..., quality:)`, `TaskRequest.quality` and CLI `-q/--quality`.
- **Playlist Type Detection**: `M3U8Falcon.parse()` now returns `.master` for master playlists (previously they were parsed as empty media playlists).
- `FFmpegInvocationTests` and `MasterPlaylistTests` suites.
- `RegressionTests` suite (16 tests) covering the fixes above.

### Changed
- **AES-128 No Longer Decrypted by FFmpeg**: FFmpeg used to fetch keys itself (without the configured headers, so key servers often answered 403), replaced every key with the first one when a custom key was given (breaking key rotation), and read remote-controlled playlists with the `file` protocol enabled. FFmpeg is now only used for SAMPLE-AES.
- **`createTask` Built on `startTask`**: Same blocking behavior, but cancelling the caller now cancels the download.
- **The Library No Longer Prints**: Progress bars, "✅ File saved", timing summaries and variant/audio notices were printed to stdout from library code. They are now `DownloadEvent`s; the CLI renders them (`ConsoleEventPrinter`). Library users that relied on this output must pass an `onEvent` handler.
- **Logs Go to stderr, Synchronously**: Log lines were printed asynchronously to stdout (last lines lost on exit, mixed with program output). They are now written synchronously to stderr; concurrent lines never interleave.
- **Warnings Visible by Default**: `Logger.warning` was emitted at `.info` and hidden at the default `.error` level; warnings now show at `.error` ("errors and warnings") with a `WARN` label.
- **Parser Diagnostics**: Debug-build `print`s in the parser were replaced by logging: skipped malformed tags are warnings, unsupported tags are `verbose`.
- **CLI Output**: Errors and warnings go to stderr. On a terminal the progress line is cleared before each redraw (no leftover characters such as `1 KB/sytes/s`); when stdout is redirected, a progress line is printed every 10 % instead of carriage-return updates.

### Fixed
- **Task Cancellation**: `cancelTask(taskId:)` only changed the status and decremented the active-task counter (which was decremented again when the task ended); it now really stops the task, and the counter is released exactly once.
- **Unusable Task IDs**: IDs were `String.hash` of the URL (randomized per process, identical for concurrent downloads of the same URL) and not returned to callers; they are now UUIDs exposed via the task handle.
- **Live Task Status**: `getTaskStatus` now reports `.downloading(progress:)` and `.processing`; finished-task records are capped at 100 instead of growing forever.
- **DRM-Only Streams**: Playlists offering only non-identity key formats (e.g. FairPlay) were treated as unencrypted and produced unplayable files; they now fail with `unsupportedEncryption`.
- **Tags Between `#EXTINF` and URI Applied to the Wrong Segment**: The normalization introduced earlier moved such tags (e.g. `#EXT-X-KEY`, `#EXT-X-DISCONTINUITY`) after the URI, making them apply to the next segment; they now precede the `#EXTINF`.
- **FFmpeg Can Be Stopped**: External commands now honor a timeout and Swift task cancellation. The process receives SIGTERM, then SIGKILL after a 2 s grace period; callers get `ProcessingError.timeout` / `CancellationError` instead of a raw signal exit status. `CancellationError` is no longer wrapped into `ProcessingError` by the command executor or the task manager, and cancelled tasks are marked `.cancelled`.
- **Linux: Children Inherited a Blocked SIGTERM**: Processes spawned from Swift concurrency threads inherited a signal mask blocking SIGTERM/SIGINT, so they could not be terminated gracefully. They are now spawned with an empty signal mask.
- **No HTTP Caching**: The network client no longer uses a URL cache (`returnCacheDataElseLoad` with 100 MB disk cache); live/event playlists were served stale and segments wasted cache space.
- **429 / 408 Retried, `Retry-After` Honored**: These statuses are now retried; a server `Retry-After` (seconds or HTTP-date, capped at 60 s) lengthens the backoff. `NetworkError` exposes `statusCode` and `retryAfter`.
- **Extractor Registry Data Race**: `DefaultM3U8ExtractorRegistry` (declared `Sendable`) mutated its dictionaries without synchronization; concurrent use could crash. All state is now lock-protected (never held across `await`).
- **Registry Domain Matching**: Suffix matching now respects label boundaries (`evilyoutube.com` no longer matches `youtube.com`) and is case-insensitive.
- **Duplicate Page Fetch**: When no extractor found links, the default extractor ran twice; it now runs once.
- **Non-UTF-8 Playlists**: `downloadContent` returned an empty string for non-UTF-8 content (reported as "empty content"). Text is now decoded strictly as UTF-8, then UTF-16 (BOM), then lossily, keeping tags and ASCII URIs intact. Pages in legacy encodings (e.g. GBK) no longer fail link extraction.
- **FFmpeg Argument Order**: Global options (`-hide_banner -nostdin -loglevel`) and input options (`-fflags +genpts`) now precede `-i`; the output path is always last. Previously `-v verbose` was appended after the output (ignored) and `decryptSegment` placed `-hwaccel` after `-i` (rejected by FFmpeg).
- **Pointless Hardware-Acceleration Probe Removed**: Stream copy (`-c copy`) does not decode, so `-hwaccel` had no effect while costing an extra `ffmpeg -hwaccels` run per call.
- **FFmpeg Errors No Longer Swallowed**: Failures now surface FFmpeg's real exit code and stderr (tail-truncated) instead of "Unknown error after N attempts". Only network-related failures are retried; deterministic ones fail immediately. When both decrypt strategies fail, the error of the local-playlist attempt is reported.
- **Concat List Escaping**: Single quotes in segment file names are escaped for FFmpeg's concat demuxer.
- **Quoted Attribute Values**: Attribute lists are split on commas outside quotes only, so values like `CODECS="avc1.4d401f,mp4a.40.2"` or key URIs containing commas are no longer truncated.
- **Optional `RESOLUTION`**: `#EXT-X-STREAM-INF` only requires `BANDWIDTH` (RFC 8216); audio-only variants are no longer dropped.
- **Shared Temporary Directories**: `createTemporaryDirectory` never returns an existing directory anymore (names include a UUID and creation fails on collision). Concurrent downloads of the same URL started within the same millisecond previously shared — and deleted — one working directory.
- **Concurrent Task Isolation**: Each download task now uses its own working directory instead of a shared actor property, so concurrent tasks no longer overwrite each other's temporary directory across suspension points.
- **Segment File-Name Collisions**: Sequential and sanitized modes save segments under index-based names (`segment_000000.ts`, ...). Default mode keeps the remote filename and fails with `pipelineModeMismatch` when two segments would share that name, instead of silently overwriting.
- **CRLF / BOM Playlists**: The parser now accepts CRLF and CR line endings and a leading UTF-8 BOM; previously CRLF playlists lost every segment URI.
- **Tags Between `#EXTINF` and URI**: Tags such as `#EXT-X-PROGRAM-DATE-TIME`, `#EXT-X-DISCONTINUITY` or `#EXT-X-KEY` placed between `#EXTINF` and its URI no longer replace the segment URI.
- **Invalid Segment URIs**: Unresolvable segment URIs now raise `ProcessingError.invalidURL` instead of being silently dropped (which produced incomplete videos); unescaped spaces are percent-encoded.
- **Temporary Directory Leak**: The working directory is now removed when a task fails, not only on success.
- **Output File Overwrite / False Success**: When the output name is taken, `name_1`, `name_2`, ... are tried until a free name is found; copy failures are propagated instead of printing "File saved".
- **Local Encrypted Playlists**: The local playlist used for decrypt+combine is now written for `.local` sources too, with relative key/init URIs made absolute.
- **Local Segment Files**: `file://` and relative local segment URIs are copied from disk instead of being fetched through the HTTP client.
- **SAMPLE-AES Keys and Combine Mode**: SAMPLE-AES keys are prefetched with the configured headers; FFmpeg decrypt+combine honors `DownloadMode`.
- **Custom Key Rewrite**: `--key` / `.customAES128` rewrites encrypted `#EXT-X-KEY` lines and leaves `METHOD=NONE` unchanged.
- **Task Handle Options**: `startTask` keeps `mode` and `keepTempFiles` when it wraps the request event handler.
- **Disguised Headers & Dangling `#EXTINF`**: Smart/transcode combine refuses unstripped BMP/PNG/GIF prefixes so 1×1 disguise headers cannot be encoded into blank videos; sanitizer I/O errors are reported instead of ignored; dangling or consecutive `#EXTINF` tags no longer swallow following `#EXT-X-...` tags as segment URIs.
- **DI Reconfiguration**: Calling `initialize(with:)` again now replaces cached singletons (configuration, network client, task manager) instead of silently keeping the first ones.
- **Zero Concurrent Tasks**: `maxConcurrentTasks` is clamped to at least 1; with `maxConcurrentDownloads < 4` every task was previously rejected.
- **Linux Build**: Added the missing `FoundationNetworking` import in `NetworkError.swift`.

## [1.3.2] - 2026-05-21

### Added
- **Centralized Versioning System**: Standardized release versioning with `/VERSION` as the single source of truth, supported by automation scripts (`generate-version.sh` and `generation+commit-version.sh`) that sync variables into CLI targets.
- **Decryption Key Upfront Validation**: Added hexadecimal structure validation (exact 32-character, 16-byte length checks) on input `--key` and `--iv` parameters in the download command before executing downloads.

### Changed
- **Unified Dependency Injection**: Standardized DI resolution logic across commands using `GlobalDependencies.shared.resolve` under a unified dependency model.
- **Type-Safe Option Transforms**: Configured custom enums parsing natively using `ExpressibleByArgument` with `@Option(transform:)` mappings inside extraction sub-commands.
- **Dot-Delimited Host Matching**: Enforced dot-delimited sub-domain validations (`host == domain || host.hasSuffix("." + domain)`) in the YouTube crawler extractor to avoid suffix-bypass vulnerabilities.

### Fixed
- **Objective-C Collision Prevention**: Fixed symbol type conflicts between custom CLI commands and Foundation's `objc_method` pointers.
- **Tilde Path Expansion**: Resolved path resolving issues in dynamic local downloads to successfully handle file scheme descriptors and expand local folders prefixed by `~`.

## [1.3.1] - 2026-05-06

### Added
- **URL Pipeline Support**: Enhanced download command to consume M3U8 video stream URLs directly from `stdin` when executed in non-TTY (piped) shell sessions.

## [1.3.0] - 2025-11-28

### Added
- **Decryption Strategy Integration**: Introduced the dynamic `DecryptionStrategy` enum configuration enabling robust custom AES-128 key and IV decryption parameters.
- **File System Support**: Enhanced directories and path checking helper implementations inside the file systems layer.

## [1.2.5] - 2026-05-21

### Added
- **Key Check Integration**: Expanded parameter checks to ensure secure download executions.
- **Local File Scheme Check**: Integrated compatibility layers for local file systems references inside core download tasks.

## [1.2.4] - 2026-05-06

### Added
- **Local Playlists Support**: Enabled formatting and parser supports for parsing customized local M3U8 playlist configurations.
- **Command Output Metrics**: Introduced the `CommandExecutionResult` output metrics schema to record process results in detail.

## [1.2.3] - 2025-12-26

### Fixed
- **Code Optimization**: Fixed compiler warnings and adjusted default values in testing environments to improve performance test speeds.

## [1.2.2] - 2025-11-19

### Added
- **Network Pipeline**: Integrated retry workflows, exponential backoffs, and concurrent connection pooling interfaces inside the core parser workflows.

## [1.2.1] - 2025-11-19

### Added
- **Constants Definition**: Defined custom processing parameters under a unified constants schema.

## [1.2.0] - 2025-11-17

### Added
- **Linux Concurrency Strategy**: Authored custom multi-threading implementations utilizing standard locking strategies (`NSLock`) and thread safe dispatch systems rather than raw atomic wrappers.
- **Platform-Agnostic Streams**: Completed custom `URLSessionDataDelegate` adapters and platform-specific background processes to fully support Linux CLI download executions.
- **Dynamic Path Discoveries**: Enhanced path resolution routines and integrated environment variable searches for external binaries like FFmpeg.

## [1.1.0] - 2025-11-17

### Added
- **Swift Testing Framework Integration**: Migrated test targets from XCTest to the modern Swift Testing suite.
- **Detailed Error Logging**: Enhanced CLI error logs with actionable repair advice and metrics reporting.

## [1.0.1] - 2025-11-14

### Fixed
- **Linux Compatibility**: Removed unused Foundation CryptoKit module imports to facilitate seamless compilation on Linux setups.

## [1.0.0] - 2025-11-13

### Added
- **Initial Release**: Core Swift 6 library & CLI engine for downloading, parsing, and combining M3U8 video segments using FFmpeg, equipped with dual-language document sets.

[Unreleased]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.4.0...HEAD
[1.4.0]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.3.2...v1.4.0
[1.3.2]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.3.1...v1.3.2
[1.3.1]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.2.5...v1.3.0
[1.2.5]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.2.4...v1.2.5
[1.2.4]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.2.3...v1.2.4
[1.2.3]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.2.2...v1.2.3
[1.2.2]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.2.1...v1.2.2
[1.2.1]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.0.1...v1.1.0
[1.0.1]: https://github.com/ftitreefly/m3u8-falcon/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/ftitreefly/m3u8-falcon/releases/tag/v1.0.0

