# EveryFile

**Instant, 100% free, zero-telemetry native macOS file search — built in pure Swift 6 + AppKit/SwiftUI.**

Modeled after [Voidtools Everything 1.5](https://www.voidtools.com/everything-1.5/), EveryFile indexes millions of files across APFS, HFS+, and external volumes into a compact Structure-of-Arrays (SoA) RAM arena, updates live via `FSEvents`, and delivers sub-15ms keystroke-to-result search.

> **100% Free Forever.** No paywalls, no trials, no telemetry, no background network calls.
> If EveryFile saves you time, follow Aung Myo Kyaw on [GitHub](https://github.com/AungMyoKyaw) and [LinkedIn](https://www.linkedin.com/in/aungmyokyaw).

## Highlights

- **Sub-15ms Search & < 120 MB RAM (1M files)**: Zero-ARC parallel `QueryEvaluator` over a contiguous UTF-8 SoA arena.
- **Native Darwin Syscall Indexing**: Multi-threaded `getattrlistbulk` walker, APFS SSV + `/System/Volumes/Data` firmlink canonicalization, strict `SF_DATALESS` iCloud non-hydration safety, and persistent `.efdb` snapshots.
- **Full Everything 1.5 Query Syntax**: `AND` / `|` / `!` / `<...>` / `"..."` / `*` / `?`, modifiers (`case:`, `regex:`, `path:`, `folder:`, `file:`, `ww:`, `diacritics:`, `fuzzy:`), and functions (`ext:`, `size:`, `dm:`, `dc:`, `len:`, `depth:`, `parent:`, `content:`, `dupe:`, `sizedupe:`, `sha256dupe:`, `width:`, `height:`, `duration:`).
- **Dual Distribution**:
  - **EveryFile Direct** (Notarized DMG + Homebrew Cask `everyfile`): Full Disk Access whole-disk indexing + `ef` CLI + `ef mcp` server.
  - **EveryFile Mac App Store**: App Sandboxed with Security-Scoped Bookmarks onboarding.
- **Power Tools Built In**:
  - Dense 120Hz AppKit `NSTableView` + toggleable Quick Look pane (`Cmd+P`) + Result Omissions (1-click dev presets).
  - Menu Bar resident with global hotkeys (`Option+Space` main table, `Cmd+Option+Space` floating Quick-Find HUD).
  - **Batch Rename** (`Cmd+Shift+R`) with regex, tokens (`{name}`, `{ext}`, `{num:03}`, `{date}`, `{parent}`), collision preview, and full Undo stack.
  - **Duplicate Finder** (`sha256dupe:`, `sizedupe:`, `dupe:`) with 3-phase size → 4KB fingerprint → streaming `CryptoKit.SHA256`.
  - **`ef` CLI & MCP Server (`ef mcp`)**: Query your live index from scripts or AI coding agents via stdio JSON-RPC 2.0.

## Build & Test

```bash
# Run unit tests + 1M-entry RAM & latency release gates
make test

# Generate Xcode project and build both Direct & Mac App Store targets
make build-direct
make build-mas

# Build Universal DMG (arm64 + x86_64) with embedded ef CLI
make dmg
```

## CLI & MCP Usage

```bash
# Instant search via IPC (or --offline snapshot)
ef "ext:swift QueryEvaluator"
ef "size:>50mb dm:7d" -s size -r -n 20
ef --dupe sha256 --json

# Start Model Context Protocol (MCP) stdio server for AI coding agents
ef mcp
```
