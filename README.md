# M3U8Falcon

<!-- markdownlint-disable-next-line MD033 -->
<img src="Logo-512px.png" alt="M3U8Falcon logo" width="300">

[![GitHub Release](https://img.shields.io/github/v/release/ftitreefly/m3u8-falcon?color=8A2BE2)](https://github.com/ftitreefly/m3u8-falcon/releases)
[![min macOS](https://img.shields.io/badge/macOS-12.0+-silver)](#)
[![Linux](https://img.shields.io/badge/Linux-supported-success)](#)
[![Swift](https://img.shields.io/badge/Swift-6.0+-orange)](#)
[![License](https://img.shields.io/badge/License-MIT-blue)](#)

[中文文档](README_zh.md) | English

A Swift 6 library and CLI for downloading, parsing and converting HLS (M3U8) streams on macOS and Linux.

## ✨ Features

- 🚀 **Concurrent downloads** with retries (honours `Retry-After`), timeouts and real cancellation, including of a running FFmpeg
- 🧩 **Composable `(1|2|3) × (a|b|c|d)` pipeline**: freely combine segment download strategies (`1` original filename, `2` sequential index naming, `3` disguised BMP/PNG/GIF header stripping) with FFmpeg combine strategies (`a` `.ts`/`.m4s` natural sort, `b` playlist-order copy, `c` enhanced remux + fallback, `d` forced H.264/AAC transcode)
- 🎚️ **Master playlists**: picks the highest (or lowest) bandwidth variant automatically, downloads `#EXT-X-MAP` / `#EXT-X-BYTERANGE` media, and muxes separate audio renditions
- 🔐 **AES-128**: decrypted in-process, with key rotation, explicit/sequence IVs and custom keys; SAMPLE-AES via FFmpeg
- 🌐 **Custom headers** (Referer, Cookie, …) for playlists, segments and keys
- 📡 **Events instead of printing**: progress, variant choice, warnings and a final summary
- 🔌 **Extensible**: protocol-based services and pluggable link extractors

## 🚀 Quick Start

Install FFmpeg (`brew install ffmpeg`, `apt install ffmpeg`, `dnf install ffmpeg`, `pacman -S ffmpeg`), then add the package:

```swift
dependencies: [
    .package(url: "https://github.com/ftitreefly/m3u8-falcon.git", from: "1.4.0")
]
```

```swift
import M3U8Falcon

await M3U8Falcon.initialize()
try await M3U8Falcon.download(
    url: URL(string: "https://example.com/video.m3u8")!,
    name: "my-video"            // saved to ~/Downloads unless savedDirectory is given
)
```

Or from the command line:

```bash
m3u8-falcon https://example.com/video.m3u8 -n my-video

# Resolve a page URL with yt-dlp, then download the HLS stream
yt-dlp -g url | m3u8-falcon
```

## 🖥️ CLI

```bash
m3u8-falcon <url> [-n name] [-o dir] [-q highest|lowest] [-m 1|2|3|<1-3><a-d>] [--keep-temp] [-H 'Name: value']... [--key hex] [--iv hex] [-v]
```

| Short | Long | Description |
|-------|------|-------------|
| `-n` | `--name` | Output file name (`.mp4`) |
| `-o` | `--output` | Output directory (default: Downloads) |
| `-q` | `--quality` | Variant from a master playlist: `highest` (default) or `lowest` |
| `-m` | `--mode` | Presets `1` (`1a`), `2` (`2b`), `3` (`3c`), `transcode` (`3d`), or any `[1-3][a-d]` combination |
| — | `--keep-temp` | Keep temporary segment directory (`master_file.m3u8`, `local_file.m3u8`, `local_file_reformatted.m3u8`, `decryption_key.key`, `file_list.txt`, segments) |
| `-H` | `--header` | Extra HTTP header for all requests, including keys (repeatable) |
| — | `--key`, `--iv` | Custom AES-128 key / IV (32 hex digits) |
| `-v` | `--verbose` | Verbose output |

### Pipeline Modes (`-m, --mode`: Download `1|2|3` × Combine `a|b|c|d`)

`-m` accepts quick presets (`1` = `1a`, `2` = `2b`, `3` = `3c`, `transcode` = `3d`) or any two-part code (`1b`, `2c`, `3b`, `3d`, `2+c`, …):

| Download (`1..3`) | Behavior | Combine (`a..d`) | Behavior |
|-------------------|----------|------------------|----------|
| **`1`** (`original`) | Keep remote filename (`url.lastPathComponent`) | **`a`** (`natural`) | Scan `.ts`/`.m4s` files in natural filename order + lossless `-c copy` |
| **`2`** (`sequential`) | Rename sequentially (`segment_000000.ts`, normalizing missing/non-media extensions) | **`b`** (`playlist`) | Combine strictly in M3U8 playlist order + lossless `-c copy` |
| **`3`** (`sanitized`) | `2` + strip disguised BMP/PNG/GIF/JPEG prefixes ahead of MPEG-TS packets | **`c`** (`smart`) | Playlist order + enhanced FFmpeg remux (`timed_id3` filtering, timestamp repair) + H.264/AAC fallback |
| | | **`d`** (`transcode`) | Playlist order + forced unified H.264/AAC re-encoding (for ad-stitched / multi-resolution streams) |

Common combinations:
- `1` / `1a` *(default)*: standard numbered `.ts` playlists
- `2` / `2b`: extensionless or non-numbered UUID segments (`3476b235…`)
- `3` / `3c`: image-CDN disguised TS streams (1×1 BMP/PNG/GIF header) or streams with `timed_id3` / broken timestamps
- `1b`: keep original remote filenames (even without `.ts`) while combining in M3U8 playlist order
- `3b`: strip disguised headers + strict lossless `-c copy` only (fail fast instead of CPU re-encoding)
- `3d` / `2d`: force H.264/AAC re-encoding for ad-inserted streams with mid-playlist codec/resolution changes

```bash
# Preset 2 (2b): extensionless or non-numbered UUID segments
m3u8-falcon https://example.com/video.m3u8 --mode 2

# Preset 3 (3c): BMP/PNG-disguised TS segments + enhanced FFmpeg remux
m3u8-falcon https://example.com/video.m3u8 --mode 3 --keep-temp

# Custom combinations: 1b (original names + playlist order), 3b (strip header + copy only), 3d (strip + transcode)
m3u8-falcon https://example.com/video.m3u8 -m 1b --keep-temp
m3u8-falcon https://example.com/video.m3u8 -m 3d

# Sites that check Referer/Cookie
m3u8-falcon https://example.com/video.m3u8 -H "Referer: https://example.com/" -H "Cookie: session=abc"

# URL from stdin, or a local playlist (~ and file:// supported)
echo "https://example.com/video.m3u8" | m3u8-falcon -n piped
yt-dlp -g url | m3u8-falcon
m3u8-falcon ~/playlist.m3u8 -n local
```

`download` is the default subcommand, so `m3u8-falcon <url>` equals `m3u8-falcon download <url>`.

## 📖 Library

### Configuration

```swift
let config = DIConfiguration(
    ffmpegPath: "/opt/homebrew/bin/ffmpeg",   // auto-detected when nil
    maxConcurrentDownloads: 10,
    downloadTimeout: 60,
    retryAttempts: 3,
    logLevel: .info
).addingHeaders(["Referer": "https://example.com/"])

await M3U8Falcon.initialize(with: config)
```

### Events, background downloads and cancellation

The library never prints. Progress and results arrive as `DownloadEvent`s; logs go to stderr.

```swift
try await M3U8Falcon.download(url: videoURL, quality: .lowest) { event in
    switch event {
    case .variantSelected(let variant): print("variant:", variant.summary)
    case .progress(let progress):       print("\(progress.completedSegments)/\(progress.totalSegments)")
    case .completed(let summary):       print("saved to", summary.outputURL.path)
    default: break
    }
}

// Or run in the background and cancel at any time
let handle = try await M3U8Falcon.startDownload(url: videoURL, name: "video")
Task { for await event in handle.events { /* … */ } }
// handle.cancel()
let summary = try await handle.result()

// Route logs into your own logger
Logger.configure(.production())
Logger.setOutputHandler { line in myLogger.info(line) }
```

### Pipeline Modes (`DownloadMode`)

Use presets (`.default` = `1a`, `.sequential` = `2b`, `.smart` = `3c`, `.transcode` = `3d`) or compose any `SegmentDownloadStrategy` × `SegmentCombineStrategy` pair:

```swift
// Preset 3c (.smart): strip disguised BMP/PNG/GIF headers + enhanced FFmpeg remux & fallback
let summary = try await M3U8Falcon.download(
    url: disguisedPlaylistURL,
    name: "cdn-stream",
    mode: .smart,
    keepTempFiles: true // summary.tempDirectoryURL holds the retained temp path
)

// Custom combo 3b: strip disguised headers + strict lossless copy only (no transcode fallback)
try await M3U8Falcon.download(
    url: disguisedPlaylistURL,
    name: "lossless-only",
    mode: DownloadMode(download: .sanitized, combine: .playlist) // or DownloadMode(code: "3b")!
)

// Custom combo 2d: sequential index naming + forced H.264/AAC re-encoding
try await M3U8Falcon.download(
    url: adStitchedURL,
    name: "unified",
    mode: DownloadMode(download: .sequential, combine: .transcode)
)
```

### Encryption

AES-128 streams are decrypted automatically: each key is fetched once (with your headers and retry policy), segments are decrypted in-process (CommonCrypto on Apple platforms, a portable implementation on Linux — use a release build there for full speed). Because decryption runs right after download (before disguised-header stripping and FFmpeg combining), custom `--key` / `--iv` works across all pipeline modes (`1a`–`3d`). DRM-only streams (e.g. FairPlay) fail with a clear error. To supply the key yourself:

```swift
try await M3U8Falcon.download(
    url: encryptedURL,
    strategy: .customAES128(key: "0123456789abcdef0123456789abcdef")  // iv: optional
)
```

### Parsing

```swift
switch try await M3U8Falcon.parse(url: playlistURL) {
case .master(let master): print("\(master.tags.streamTags.count) variants")
case .media(let media):   print("\(media.tags.mediaSegments.count) segments")
case .cancelled:          break
}
```

## 🛠️ Development

```bash
git clone https://github.com/ftitreefly/m3u8-falcon.git && cd m3u8-falcon
swift build
swift test
swift run m3u8-falcon https://example.com/video.m3u8 -v
```

## 📚 Documentation

[Quick Start](Docs/QUICKSTART.md) · [User Guide](Docs/USER_GUIDE.md) · [Developer Guide](Docs/DEVELOPER_GUIDE.md) · [Linux Support](Docs/LINUX_SUPPORT.md) · [Project Overview](Docs/PROJECT_OVERVIEW.md) · [Changelog](CHANGELOG.md)

Questions and bugs: [Issues](https://github.com/ftitreefly/m3u8-falcon/issues) · [Discussions](https://github.com/ftitreefly/m3u8-falcon/discussions). If the project helps you, a ⭐️ is appreciated.

## 📄 License

MIT — see [LICENSE](LICENSE).

<details>
<summary>Third-party notice: go-swifty-m3u8 (MIT)</summary>

This project includes code adapted from [go-swifty-m3u8](https://github.com/gal-orlanczyk/go-swifty-m3u8):

```text
Copyright (c) Gal Orlanczyk

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

</details>
