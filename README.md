# EveryFile

**Instant, 100% free, zero-telemetry native macOS file search — built in pure Swift 6 + AppKit/SwiftUI.**

Modeled after [Voidtools Everything 1.5](https://www.voidtools.com/everything-1.5/), EveryFile indexes millions of files across APFS, HFS+, and external volumes into an ultra-compact Structure-of-Arrays (SoA) RAM arena, updates live via `FSEvents`, and delivers single-digit millisecond search.

![EveryFile macOS Screenshot](docs/assets/everyfile-screenshot.png)

> **100% Free Forever.** No paywalls, no trials, no telemetry, no background network calls.
> If EveryFile saves you time, follow Aung Myo Kyaw on [GitHub](https://github.com/AungMyoKyaw) and [LinkedIn](https://www.linkedin.com/in/aungmyokyaw).

## Verified Benchmarks (Apple Silicon, macOS 15+)

Measured live on a real **9,923,127-file** APFS Mac:

| Metric | Measured Result |
|---|---|
| **Live IPC Query (9.92M files)** | **`4.53 ms`** (`4.32 ms` `--offline`) |
| **Compressed Index on Disk (`.efdb` v2 LZ4)** | **`193 MB`** (`~19.4 MB` per 1M files) |
| **In-Memory SoA Arena** | **`~42 B/entry`** (`405 MB` arena for 9.92M files) |
| **App Launch Latency (`XCTApplicationLaunchMetric`)** | **`0.358 s`** avg |
| **Background Network Sockets** | **`0`** (verified via `lsof -a -nP -i`) |

## Highlights

- **Ultra-Compact SoA Engine**: Single UTF-8 name arena (on-the-fly branchless ASCII case folding), sentinel-terminated offsets, `UInt32` timestamps & sizes with `≥ 4 GiB` overflow map, POSIX `pthread_rwlock_t` zero-CoW concurrency, and streaming LZ4 `.efdb` snapshots via Apple's native `Compression` framework.
- **Native Darwin Syscall Indexing**: Multi-threaded `getattrlistbulk` walker, APFS SSV + `/System/Volumes/Data` firmlink canonicalization, `(st_dev, st_ino)` mount/cycle deduplication, and strict `SF_DATALESS` iCloud non-hydration safety.
- **Full Everything 1.5 Query Syntax**: `AND` / `|` / `!` / `<...>` / `"..."` / `*` / `?`, modifiers (`case:`, `regex:`, `path:`, `folder:`, `file:`, `ww:`, `diacritics:`, `fuzzy:`), and functions (`ext:`, `size:`, `dm:`, `dc:`, `len:`, `depth:`, `parent:`, `content:`, `dupe:`, `sizedupe:`, `sha256dupe:`, `width:`, `height:`, `duration:`).
- **Power Tools Built In**:
  - Dense 120Hz AppKit `NSTableView` + Quick Look pane (`Cmd+P`) + Result Omissions (1-click dev presets).
  - Menu Bar resident with global hotkeys (`Option+Space` main window, `Cmd+Option+Space` floating Quick-Find HUD).
  - **Batch Rename** (`Cmd+Shift+R`) with regex, tokens (`{name}`, `{ext}`, `{num:03}`, `{date}`, `{parent}`), collision preview, and full Undo stack.
  - **Duplicate Finder** (`sha256dupe:`, `sizedupe:`, `dupe:`) with 3-phase size → 4 KB head/tail fingerprint → streaming `CryptoKit.SHA256`.
  - **`ef` CLI & MCP Server (`ef mcp`)**: Query your live index from scripts or AI coding agents via stdio JSON-RPC 2.0.

## Installation

EveryFile ships as a **single, unified App Sandboxed build** (zero network entitlement, Security-Scoped Bookmarks — choose your Home folder, projects, external drives, or any volume you want to index):

### Homebrew Cask (with `ef` CLI & `ef mcp`)

```bash
brew install --cask AungMyoKyaw/tap/everyfile
```

### Mac App Store

Install directly from the Mac App Store (same native Swift 6 sandboxed build).

## CLI & MCP Usage

```bash
# Instant search via live IPC (or --offline against everyfile.efdb)
ef "ext:swift QueryEvaluator"
ef "size:>50mb dm:7d" -s size -r -n 20
ef --dupe sha256 --json

# Launch GUI pre-filtered to a query
EveryFile --query "ext:swift path:everyfile/Sources"

# Start Model Context Protocol (MCP) stdio server for AI coding agents
ef mcp
```

## Build & Test from Source

Requires macOS 15.0+, Xcode 16+, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
# Run unit tests + 1M-entry RAM & latency release gates
make test

# Generate Xcode project and build unified Sandboxed EveryFile.app
make build

# Build Universal DMG (arm64 + x86_64) with embedded ef CLI
make dmg
```

## License

[MIT](LICENSE) © 2026 Aung Myo Kyaw
