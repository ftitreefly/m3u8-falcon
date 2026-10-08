# M3U8Falcon

<!-- markdownlint-disable-next-line MD033 -->
<img src="Logo-512px.png" alt="M3U8Falcon 标志" width="300">

[![GitHub Release](https://img.shields.io/github/v/release/ftitreefly/m3u8-falcon?color=8A2BE2)](https://github.com/ftitreefly/m3u8-falcon/releases)
[![min macOS](https://img.shields.io/badge/macOS-12.0+-silver)](#)
[![Linux](https://img.shields.io/badge/Linux-supported-success)](#)
[![Swift](https://img.shields.io/badge/Swift-6.0+-orange)](#)
[![License](https://img.shields.io/badge/License-MIT-blue)](#)

中文文档 | [English](README.md)

用于下载、解析和转换 HLS（M3U8）流的 Swift 6 库与命令行工具，支持 macOS 和 Linux。

## ✨ 特性

- 🚀 **并发下载**：自动重试（遵循 `Retry-After`）、超时控制，可真正取消（包括正在运行的 FFmpeg）
- 🎚️ **主播放列表**：自动选择码率最高（或最低）的变体
- 🔐 **AES-128**：进程内解密，支持密钥轮换、显式/序列号 IV 和自定义密钥；SAMPLE-AES 交给 FFmpeg
- 🌐 **自定义请求头**（Referer、Cookie 等），作用于列表、分片和密钥请求
- 📡 **事件回调而非打印**：进度、变体选择、警告和最终结果
- 🔌 **可扩展**：基于协议的服务和可插拔的链接提取器

## 🚀 快速开始

先安装 FFmpeg（`brew install ffmpeg`、`apt install ffmpeg`、`dnf install ffmpeg`、`pacman -S ffmpeg`），再添加依赖：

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
    name: "my-video"            // 未指定 savedDirectory 时保存到 ~/Downloads
)
```

或者使用命令行：

```bash
m3u8-falcon https://example.com/video.m3u8 -n my-video
```

## 🖥️ 命令行

```bash
m3u8-falcon <url> [-n 名称] [-o 目录] [-q highest|lowest] [-H 'Name: value']... [--key 十六进制] [--iv 十六进制] [-v]
```

| 选项 | 说明 |
|------|------|
| `-n, --name` | 输出文件名（`.mp4`） |
| `-o, --output` | 输出目录（默认：下载文件夹） |
| `-q, --quality` | 主播放列表的变体：`highest`（默认）或 `lowest` |
| `-H, --header` | 附加到所有请求（含密钥）的 HTTP 头，可重复 |
| `--key`、`--iv` | 自定义 AES-128 密钥 / IV（32 位十六进制） |
| `-v, --verbose` | 详细输出 |

```bash
# 需要 Referer/Cookie 的站点
m3u8-falcon https://example.com/video.m3u8 -H "Referer: https://example.com/" -H "Cookie: session=abc"

# 从标准输入读取 URL，或使用本地播放列表（支持 ~ 和 file://）
echo "https://example.com/video.m3u8" | m3u8-falcon -n piped
m3u8-falcon ~/playlist.m3u8 -n local

# 从网页中提取 M3U8 链接
m3u8-falcon extract "https://example.com/video-page"
```

`download` 是默认子命令，`m3u8-falcon <url>` 等同于 `m3u8-falcon download <url>`。

## 📖 库的使用

### 配置

```swift
let config = DIConfiguration(
    ffmpegPath: "/opt/homebrew/bin/ffmpeg",   // 为 nil 时自动查找
    maxConcurrentDownloads: 10,
    downloadTimeout: 60,
    retryAttempts: 3,
    logLevel: .info
).addingHeaders(["Referer": "https://example.com/"])

await M3U8Falcon.initialize(with: config)
```

### 事件、后台下载与取消

库本身不打印任何内容。进度和结果通过 `DownloadEvent` 回调，日志写到 stderr。

```swift
try await M3U8Falcon.download(url: videoURL, quality: .lowest) { event in
    switch event {
    case .variantSelected(let v): print("变体:", v.summary)
    case .progress(let p):        print("\(p.completedSegments)/\(p.totalSegments)")
    case .completed(let s):       print("已保存到", s.outputURL.path)
    default: break
    }
}

// 或者在后台运行，随时取消
let handle = try await M3U8Falcon.startDownload(url: videoURL, name: "video")
Task { for await event in handle.events { /* … */ } }
// handle.cancel()
let summary = try await handle.result()

// 把日志接入你自己的日志系统
Logger.configure(.production())
Logger.setOutputHandler { line in myLogger.info(line) }
```

### 加密

AES-128 流会自动解密：每个密钥只下载一次（使用相同的请求头和重试策略），分片在进程内解密（Apple 平台用 CommonCrypto，Linux 用可移植实现，Linux 上请使用 release 构建以获得完整速度）。只提供 DRM（如 FairPlay）的流会给出明确错误。也可以自行提供密钥：

```swift
try await M3U8Falcon.download(
    url: encryptedURL,
    strategy: .customAES128(key: "0123456789abcdef0123456789abcdef")  // iv 可选
)
```

### 解析

```swift
switch try await M3U8Falcon.parse(url: playlistURL) {
case .master(let master): print("\(master.tags.streamTags.count) 个变体")
case .media(let media):   print("\(media.tags.mediaSegments.count) 个分片")
case .cancelled:          break
}
```

## 🛠️ 开发

```bash
git clone https://github.com/ftitreefly/m3u8-falcon.git && cd m3u8-falcon
swift build
swift test
swift run m3u8-falcon https://example.com/video.m3u8 -v
```

## 📚 文档

[快速开始](Docs/QUICKSTART_zh.md) · [用户指南](Docs/USER_GUIDE_zh.md) · [开发者指南](Docs/DEVELOPER_GUIDE_zh.md) · [Linux 支持](Docs/LINUX_SUPPORT_zh.md) · [项目概览](Docs/PROJECT_OVERVIEW_zh.md) · [更新日志](CHANGELOG.md)

问题与建议：[Issues](https://github.com/ftitreefly/m3u8-falcon/issues) · [Discussions](https://github.com/ftitreefly/m3u8-falcon/discussions)。如果这个项目对你有帮助，欢迎点个 ⭐️。

## 📄 许可证

MIT，详见 [LICENSE](LICENSE)。

<details>
<summary>第三方声明：go-swifty-m3u8（MIT）</summary>

本项目包含改编自 [go-swifty-m3u8](https://github.com/gal-orlanczyk/go-swifty-m3u8) 的代码：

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
