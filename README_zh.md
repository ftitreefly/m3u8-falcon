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
- 🧩 **正交可组合 `(1|2|3) × (a|b|c|d)` 管线**：下载策略（`1` 原文件名、`2` 按序号重命名、`3` 自动剥离 BMP/PNG/GIF 伪装头）与 FFmpeg 合成策略（`a` `.ts`/`.m4s` 自然排序、`b` 按列表顺序无损拼接、`c` 增强容错混流+转码兜底、`d` 强制统一重编码）可任意自由组合
- 🎚️ **主播放列表**：自动选择码率最高（或最低）的变体，下载 `#EXT-X-MAP` / `#EXT-X-BYTERANGE` 媒体，并混流独立音轨
- 🔐 **AES-128**：进程内解密，支持密钥轮换、显式/序列号 IV 和自定义密钥；SAMPLE-AES 交给 FFmpeg
- 🌐 **自定义请求头**（Referer、Cookie 等），作用于列表、分片和密钥请求
- 📡 **事件回调而非打印**：进度、变体选择、警告和最终结果
- 🔌 **可扩展**：基于协议的服务和可插拔的链接提取器

## 🚀 快速开始

先安装 FFmpeg（`brew install ffmpeg`、`apt install ffmpeg`、`dnf install ffmpeg`、`pacman -S ffmpeg`），再添加依赖：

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
    name: "my-video"            // 未指定 savedDirectory 时保存到 ~/Downloads
)
```

或者使用命令行：

```bash
m3u8-falcon https://example.com/video.m3u8 -n my-video

# 用 yt-dlp 解析页面地址，再下载 HLS 流
yt-dlp -g url | m3u8-falcon
```

## 🖥️ 命令行

```bash
m3u8-falcon <url> [-n 名称] [-o 目录] [-q highest|lowest] [-m 1|2|3|<1-3><a-d>] [--keep-temp] [-H 'Name: value']... [--key 十六进制] [--iv 十六进制] [-v]
```

| 短选项 | 长选项 | 说明 |
|--------|--------|------|
| `-n` | `--name` | 输出文件名（`.mp4`） |
| `-o` | `--output` | 输出目录（默认：下载文件夹） |
| `-q` | `--quality` | 主播放列表的变体：`highest`（默认）或 `lowest` |
| `-m` | `--mode` | 快捷预设 `1`（`1a`）、`2`（`2b`）、`3`（`3c`）、`transcode`（`3d`），或任意 `[1-3][a-d]` 组合 |
| — | `--keep-temp` | 保留临时工作目录（含 `master_file.m3u8`、`local_file.m3u8`、`local_file_reformatted.m3u8`、`decryption_key.key`、`file_list.txt` 及全部分片） |
| `-H` | `--header` | 附加到所有请求（含密钥）的 HTTP 头，可重复 |
| — | `--key`、`--iv` | 自定义 AES-128 密钥 / IV（32 位十六进制） |
| `-v` | `--verbose` | 详细输出 |

### 下载与合成组合模式（`-m, --mode`：下载 `1|2|3` × 合成 `a|b|c|d`）

`-m` 既支持单数字快捷预设（`1` = `1a`、`2` = `2b`、`3` = `3c`、`transcode` = `3d`），也支持任意双字符自由组合（如 `1b`、`2c`、`3b`、`3d`、`2+c`）：

| 下载维度（`1..3`） | 行为说明 | 合成维度（`a..d`） | 行为说明 |
|-------------------|----------|-------------------|----------|
| **`1`** (`original`) | 保留远程原始文件名（`url.lastPathComponent`） | **`a`** (`natural`) | 扫描目录内 `.ts`/`.m4s` 文件按自然文件名排序 + 标准 `-c copy` 无损拼接 |
| **`2`** (`sequential`) | 按列表序号重命名为 `segment_000000.ts`（无后缀/非媒体后缀自动补 `.ts`） | **`b`** (`playlist`) | 严格按 M3U8 列表顺序（不限后缀）+ 标准 `-c copy` 无损拼接 |
| **`3`** (`sanitized`) | 在 `2` 基础上自动检测并剥离 MPEG-TS 前的 BMP/PNG/GIF/JPEG 伪装头 | **`c`** (`smart`) | 列表顺序 + FFmpeg 增强容错混流（时间戳修复、剔除 `timed_id3` 数据轨）+ 失败自动回退 H.264/AAC 重编码 |
| | | **`d`** (`transcode`) | 列表顺序 + 直接强制 H.264/AAC 统一重编码（解决插播广告/多分辨率分片拼接卡顿） |

常用组合速查：
- `1` / `1a` *（默认）*：标准带序号的 `.ts` 分片流
- `2` / `2b`：无 `.ts` 后缀或无序号随机 UUID 分片（如 `3476b235…`）
- `3` / `3c`：图床 CDN 伪装流（1×1 BMP/PNG/GIF 图片头包裹 TS）或含 `timed_id3`/异常时间戳的复杂流
- `1b`：保留远程原始文件名（配合 `--keep-temp` 排查），同时按 M3U8 列表顺序合并
- `3b`：剥离伪装头 + 仅允许无损 `-c copy`（编码不兼容时立即报错，不触发 CPU 重编码）
- `3d` / `2d`：含贴片广告或分片编码参数突变的流，强制统一重编码确保播放流畅

```bash
# 快捷预设 2 (2b)：无 .ts 后缀或无序号的随机 UUID 分片
m3u8-falcon https://example.com/video.m3u8 --mode 2

# 快捷预设 3 (3c)：剥离 BMP/PNG 伪装图片头 + FFmpeg 增强合成（并保留临时目录）
m3u8-falcon https://example.com/video.m3u8 --mode 3 --keep-temp

# 自由组合示例：1b（原文件名 + 列表顺序合并）、3b（去伪装头 + 仅无损 copy）、3d（去伪装头 + 强制重编码）
m3u8-falcon https://example.com/video.m3u8 -m 1b --keep-temp
m3u8-falcon https://example.com/video.m3u8 -m 3d

# 需要 Referer/Cookie 的站点
m3u8-falcon https://example.com/video.m3u8 -H "Referer: https://example.com/" -H "Cookie: session=abc"

# 从标准输入读取 URL，或使用本地播放列表（支持 ~ 和 file://）
echo "https://example.com/video.m3u8" | m3u8-falcon -n piped
yt-dlp -g url | m3u8-falcon
m3u8-falcon ~/playlist.m3u8 -n local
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
    case .variantSelected(let variant): print("变体:", variant.summary)
    case .progress(let progress):       print("\(progress.completedSegments)/\(progress.totalSegments)")
    case .completed(let summary):       print("已保存到", summary.outputURL.path)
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

### 下载与合成组合模式（`DownloadMode`）

既可直接使用预设（`.default` = `1a`、`.sequential` = `2b`、`.smart` = `3c`、`.transcode` = `3d`），也可通过 `SegmentDownloadStrategy` × `SegmentCombineStrategy` 自由组合：

```swift
// 预设 3c（.smart）：自动剥离 BMP/PNG/GIF 伪装头 + FFmpeg 增强混流与转码兜底
let summary = try await M3U8Falcon.download(
    url: disguisedPlaylistURL,
    name: "cdn-stream",
    mode: .smart,
    keepTempFiles: true // summary.tempDirectoryURL 返回保留的临时目录路径
)

// 自由组合 3b：剥离伪装头 + 仅无损 copy（禁止转码兜底）
try await M3U8Falcon.download(
    url: disguisedPlaylistURL,
    name: "lossless-only",
    mode: DownloadMode(download: .sanitized, combine: .playlist) // 或 DownloadMode(code: "3b")!
)

// 自由组合 2d：按序号重命名 + 强制 H.264/AAC 统一重编码
try await M3U8Falcon.download(
    url: adStitchedURL,
    name: "unified",
    mode: DownloadMode(download: .sequential, combine: .transcode)
)
```

### 加密

AES-128 流会自动解密：每个密钥只下载一次（使用相同的请求头和重试策略），分片在进程内解密（Apple 平台用 CommonCrypto，Linux 用可移植实现，Linux 上请使用 release 构建以获得完整速度）。由于解密在下载落地后立即执行（早于伪装头剥离与 FFmpeg 合成），自定义 `--key` / `--iv` 对全部 `1a`–`3d` 管线模式均适用。只提供 DRM（如 FairPlay）的流会给出明确错误。也可以自行提供密钥：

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
