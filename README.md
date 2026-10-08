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
- 🎚️ **Master playlists**: picks the highest (or lowest) bandwidth variant automatically
- 🔐 **AES-128**: decrypted in-process, with key rotation, explicit/sequence IVs and custom keys; SAMPLE-AES via FFmpeg
- 🌐 **Custom headers** (Referer, Cookie, …) for playlists, segments and keys
- 📡 **Events instead of printing**: progress, variant choice, warnings and a final summary
- 🔌 **Extensible**: protocol-based services and pluggable link extractors

## 🚀 Quick Start

Install FFmpeg (`brew install ffmpeg`, `apt install ffmpeg`, `dnf install ffmpeg`, `pacman -S ffmpeg`), then add the package:

```swift
dependencies: [
    .package(url: "https://github.com/ftitreefly/m3u8-falcon.git", from: "1.0.0")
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
```

## 🖥️ CLI

```bash
m3u8-falcon <url> [-n name] [-o dir] [-q highest|lowest] [-H 'Name: value']... [--key hex] [--iv hex] [-v]
```

| Option | Description |
|--------|-------------|
| `-n, --name` | Output file name (`.mp4`) |
| `-o, --output` | Output directory (default: Downloads) |
| `-q, --quality` | Variant from a master playlist: `highest` (default) or `lowest` |
| `-H, --header` | Extra HTTP header for all requests, including keys (repeatable) |
| `--key`, `--iv` | Custom AES-128 key / IV (32 hex digits) |
| `-v, --verbose` | Verbose output |

```bash
# Sites that check Referer/Cookie
m3u8-falcon https://example.com/video.m3u8 -H "Referer: https://example.com/" -H "Cookie: session=abc"

# URL from stdin, or a local playlist (~ and file:// supported)
echo "https://example.com/video.m3u8" | m3u8-falcon -n piped
m3u8-falcon ~/playlist.m3u8 -n local

# Find M3U8 links in a web page
m3u8-falcon extract "https://example.com/video-page"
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
    case .variantSelected(let v): print("variant:", v.summary)
    case .progress(let p):        print("\(p.completedSegments)/\(p.totalSegments)")
    case .completed(let s):       print("saved to", s.outputURL.path)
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

### Encryption

AES-128 streams are decrypted automatically: each key is fetched once (with your headers and retry policy), segments are decrypted in-process (CommonCrypto on Apple platforms, a portable implementation on Linux — use a release build there for full speed). DRM-only streams (e.g. FairPlay) fail with a clear error. To supply the key yourself:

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
