# EveryFile — Product Requirements Document (PRD)

**Status:** Draft v1.0 (Spec Locked)  
**Author:** Aung Myo Kyaw  
**Date:** 2026-12-09  
**Repository:** `projects/life/everyfile`  
**Distribution:** Mac App Store (Sandboxed) + Direct Notarized DMG & Homebrew Cask (`everyfile`)  
**Pricing:** 100% Free Forever (No Paywall, No Trials, No Telemetry)  

---

## 1. Executive Summary & Product Thesis

**EveryFile** is a native macOS instant file search engine modeled after [Voidtools Everything 1.5](https://www.voidtools.com/everything-1.5/). It indexes millions of files across APFS, HFS+, and external volumes into a compact in-memory catalog, updates in real time via `FSEvents`, and delivers sub-15ms keystroke-to-result filtering in a dense, keyboard-first AppKit table.

### Why EveryFile Exists
- **Spotlight fails power users**: It omits dotfiles, system paths, build folders, and external/network drives inconsistently, and its index frequently lags or stalls.
- **Existing macOS alternatives compromise**: Paid tools lock core features behind $30–$50 paywalls or trials (Trawler, Cling Pro), non-indexed scanners (Find Any File) take seconds per search, and launcher-style tools trade away Everything's dense, sortable multi-column table.
- **The EveryFile Advantage**: Free forever, strictly offline (zero telemetry, zero background network calls), faster and cleaner than paid competitors, and native down to Darwin syscalls. The only ask to users is an optional, non-blocking CTA to follow the author on GitHub and LinkedIn. Source code will remain closed at v1.0 launch and open-sourced publicly in a later release.

---

## 2. Competitive Landscape

| Product | Indexing Model | Strengths | Gaps EveryFile Exploits | Pricing |
| :--- | :--- | :--- | :--- | :--- |
| **Spotlight / Finder** | System `mds` index | Built-in, content search | Skips dotfiles/system/dev dirs, inconsistent external drives, no Everything syntax | Built-in |
| **Cling** | Custom RAM index + `FSEvents` + Spotlight content | Open-source Swift, fuzzy search, offline volumes | Fuzzy launcher UI (not a dense sortable table), Pro features paywalled after 14-day trial | Freemium |
| **Trawler** | Custom persistent index | Closest Everything 1.5 feature set | Closed-source, $49.99 paywall | Paid ($49.99) |
| **Find Any File** | Live recursive scan (no index) | Exhaustive, root mode | Not instant-as-you-type (seconds to tens of seconds) | Paid / Shareware |
| **ProFind** | `searchfs` + Spotlight + optional cache | Natural language queries, OCR/ML | Heavier UI, not built around sub-15ms Everything syntax | Paid (MAS) |
| **EveryFile** | Custom SoA RAM index + `getattrlistbulk` + `FSEvents` | Classic Everything 1.5 table + strict syntax, <15ms search, <120MB RAM, dual MAS + Brew + `ef` CLI | Closed-source at v1.0 (mitigated by verifiable zero-network offline purity) | **100% Free** |

---

## 3. Target Architecture & Dual-Distribution Strategy

### 3.1 Tech Stack & Platform Floor
- **Language**: Pure **Swift 6** (strict concurrency, zero compiler/linter warnings).
- **UI**: **AppKit** (`NSTableView`, `NSWindow`, `NSStatusItem`, `QLPreviewView`, `NSPasteboard`) for 120Hz virtualized rendering over 1M+ rows + **SwiftUI** for Settings, Onboarding, About/Follow CTA, and toolbar chrome.
- **Minimum OS**: **macOS 15.0 (Sequoia)**.
- **Binary Architecture**: **Universal (`arm64` + `x86_64`)**.

### 3.2 Shared Core + Dual Targets
Because Full Disk Access does **not** bypass the macOS App Sandbox, EveryFile splits cleanly into one shared Swift Package (`EveryFileCore`) and two thin app targets behind a single `VolumeAccessProvider` protocol:

| Capability | `EveryFileDirect` (DMG + Homebrew Cask) | `EveryFileMAS` (Mac App Store) |
| :--- | :--- | :--- |
| **App Sandbox** | Disabled (Hardened Runtime + Developer ID + Notarized) | Enabled (`com.apple.security.app-sandbox`) |
| **Disk Access** | Full Disk Access (FDA) → automatic whole-disk indexing (`/` + `/Volumes/*`) | `NSOpenPanel` + Security-Scoped Bookmarks (onboarding guides user to grant `~`, `/Applications`, and external drives) |
| **CLI Binary (`ef`)** | Bundled & linked via Homebrew cask `binary` stanza | Not included (sandbox restriction) |
| **Updates** | Zero background network calls; `brew upgrade` or explicit manual "Check for Updates…" (GitHub Releases) | Managed by Mac App Store (no network entitlement) |
| **Cross-Promotion** | Links to GitHub / LinkedIn | Links to GitHub / LinkedIn; **strictly zero** mention or link to Direct/Homebrew build (App Review rule) |

---

## 4. Indexing Engine & Data-Oriented Design (`EveryFileCore`)

### 4.1 Memory Layout (Structure-of-Arrays Arena)
To hold **1,000,000 files in < 120 MB RAM**, the index must **never** allocate `Foundation.URL` or per-file Swift `String` objects:
- **Contiguous UTF-8 Name Arena (`nameBytes: [UInt8]`)**: All filenames packed sequentially.
- **Folded Search Arena (`foldedBytes: [UInt8]`)**: Pre-lowercased / diacritic-folded ASCII+UTF-8 shadow buffer for zero-allocation case-insensitive substring and SIMD scanning.
- **SoA Metadata Columns** (indexed by `EntryID: UInt32`):
  - `nameOffset: [UInt32]`, `nameLength: [UInt16]`
  - `parentId: [Int32]` (`-1` for volume roots; full path reconstructed on demand only for visible rows or `path:` queries)
  - `size: [UInt64]`
  - `dateModified: [Int64]` (Unix epoch seconds)
  - `dateCreated: [Int64]` (Unix epoch seconds)
  - `extensionId: [UInt16]` (interned extension dictionary)
  - `flags: [UInt16]` (bitmask: `isDirectory`, `isHidden`, `isSymlink`, `isDatalessCloud`, `isOmitted`)
  - `volumeId: [UInt8]`

### 4.2 Fast Initial Scan
- **Local APFS / HFS+ Volumes**: Multi-threaded work-stealing directory walker using Darwin `getattrlistbulk` requesting `ATTR_CMN_NAME`, `ATTR_CMN_OBJTYPE`, `ATTR_CMN_FLAGS`, `ATTR_CMN_MODTIME`, `ATTR_CMN_CRTIME`, `ATTR_FILE_DATALENGTH`, and `ATTR_FILE_ALLOCSIZE` in a single batched syscall per directory chunk — eliminating per-file `lstat` overhead.
- **Network Volumes (SMB/NFS)**: Adaptive fallback (`readdir` / `fts_open`) with configurable periodic refresh rather than live `FSEvents`.

### 4.3 APFS, SSV, Firmlinks & Cloud File Safety
- **SSV + `/System/Volumes/Data` Canonicalization**: Parse `/usr/share/firmlinks` and track `st_dev` + inode mount boundaries so the boot volume is indexed cleanly without duplicate paths or firmlink recursion loops, presenting canonical user-facing `/` paths.
- **Hard-Skipped Virtual/System Mounts**: `/dev`, `/System/Volumes/Preboot`, `/System/Volumes/VM`, `/System/Volumes/Update`, and Time Machine local snapshots (`.timemachine`).
- **iCloud Drive & FileProvider Safety**: Check `ATTR_CMN_FLAGS` for `SF_DATALESS` (`0x40000000`). The indexer **never** opens file descriptors for content reads, guaranteeing zero accidental iCloud hydration/downloads. Dataless entries render with a subtle cloud icon badge.
- **Default Inclusivity**: Index *every* accessible file by default (including dotfiles, `node_modules`, `.git`, `~/Library`). Users can hide clutter non-destructively via **Result Omissions** (with 1-click dev presets for `node_modules`, `.git`, `DerivedData`, `Caches`) or permanently exclude paths via **Exclude Lists**.

### 4.4 Real-Time Updates (`FSEvents`) & Binary Snapshot Persistence
- **Live Monitoring**: Per-volume `FSEventStream` with `kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer`, batching bursts on a background actor before committing atomic index diffs.
- **Snapshot Format (`everyfile.efdb`)**: Versioned, checksummed binary file storing per-volume partitions, volume UUIDs, last committed `FSEventStreamEventId`, and raw SoA arrays for direct bulk load (`< 300ms` for 1M files).
- **Warm Catch-Up**: On launch, load `everyfile.efdb` and start `FSEvents` from `sinceWhen = lastEventId`. Replay missed deltas in `< 200ms`; fall back to targeted subtree rescan only on `kFSEventStreamEventFlagMustScanSubDirs`.
- **Offline External Volumes**: Unmounted external drives remain searchable in the index (visually dimmed with an offline drive indicator) and auto-sync when remounted.

---

## 5. Query Language Specification (Everything 1.5 Compatible)

### 5.1 Grammar & Operators (Default: Deterministic Substring Matching)
- **Boolean & Grouping**:
  - Whitespace = `AND` (`invoice 2026`)
  - `|` = `OR` (`.png | .jpg`)
  - `!` = `NOT` (`!node_modules`)
  - `< ... >` = grouping (`ext:pdf <invoice | receipt>`)
  - `"..."` = literal phrase with spaces
- **Wildcards**: `*` (zero or more chars) and `?` (single char).
- **Modifiers** (composable per term, prefix `no-` to negate):
  - `case:` — case-sensitive match
  - `regex:` — ICU / Swift Regex match
  - `path:` — match against full canonical path instead of filename
  - `folder:` / `file:` — restrict to directories or regular files
  - `wholeword:` (`ww:`) — word-boundary match
  - `diacritics:` — diacritic-sensitive match
  - `fuzzy:` — opt-in subsequence fuzzy scoring (also available as a search-bar toggle)
- **Functions**:
  - `ext:pdf;docx;md` — semicolon-delimited extension filter (O(1) interned ID lookup)
  - `size:>10mb`, `size:<500kb`, `size:1mb..100mb`, `size:empty`
  - `dm:` / `date-modified:` and `dc:` / `date-created:` (`today`, `yesterday`, `7d`, `30d`, `2026-12`, `>2026-01-01`)
  - `len:>80` — filename length filter
  - `depth:3` / `depth:>4` — path depth filter
  - `parent:/Users/alice/Projects` — direct child filter

### 5.2 Evaluation & Sorting
- **Generation-Token Cancellation**: Every keystroke increments a monotonic query ID; parallel worker chunks check the token every 4,096 entries and abort stale queries immediately so typing never stutters.
- **Sorting**: Natural sort (`file2.txt` before `file10.txt`) by default; instant column click sort on `Name`, `Path`, `Size`, `Date Modified`, `Date Created`, and `Extension`.

---

## 6. UI / UX & Interaction Specification

### 6.1 Main Window (Classic Everything Layout)
- **Top Search Bar**: Monospace-capable input with subtle syntax highlighting for modifiers/operators, clear button, and quick toggles (`Match Case`, `Regex`, `Match Path`, `Fuzzy`).
- **Filter Bar**: Compact segmented/pill bar (`All`, `Folders`, `Documents`, `Images`, `Audio`, `Video`, `Archives`, `Code`, `Apps`) + user-defined saved filters.
- **Virtualized Result Table (`NSTableView`)**:
  - Dense 22pt row height (configurable Compact / Standard), native file icons (`NSWorkspace.shared.icon(forFileType:)` cached by UTI/extension to avoid disk hits), matched-substring bold highlighting, dimmed styling for hidden/offline-volume items, cloud badge for `SF_DATALESS` files.
  - Columns: `Name`, `Path`, `Size`, `Date Modified`, `Date Created`, `Extension` (reorderable, resizable, toggleable).
- **Toggleable Preview Pane (`Cmd+P`)**: Right-hand split view hosting native `QLPreviewView` (renders PDFs, images, video, audio, source code, Office/iWork docs without custom decoders).
- **Bottom Status Bar**: Indexed file count, matched result count, query time (`ms`), selected item count & combined byte size, and live indexing/FSEvents indicator.

### 6.2 Lifecycle, Hotkey & Keyboard Shortcuts
- **Menu Bar Resident**: Closing the window (`Cmd+W`) hides it while keeping the RAM index warm and `FSEvents` live. Global hotkey (default `Option+Space`, customizable) summons and focuses the search field in `< 20ms`.
- **Launch at Login**: Opt-in toggle via `SMAppService.mainApp`.
- **Clean Quit (`Cmd+Q`)**: Flushes `everyfile.efdb` atomically and exits cleanly.
- **Core Shortcuts**:
  - `Return` — Open selected file(s)
  - `Cmd+Return` — Reveal in Finder
  - `Space` — Toggle Quick Look popover (when preview pane is hidden)
  - `Cmd+Shift+C` — Copy full path(s)
  - `Cmd+C` — Copy file(s) to pasteboard
  - `Cmd+Option+T` — Open parent folder in Terminal
  - `Cmd+Delete` — Move to Trash (via `NSWorkspace.shared.recycle`)
  - Full Drag-and-Drop out of `NSTableView` to Finder, editors, Slack, and Mail.

### 6.3 Author Follow CTA (Zero-Nag)
- **First-Run Welcome Sheet**: Brief 1-screen setup (FDA prompt on Direct, Folder/Volume picker on MAS) + a single unobtrusive footer card: *"EveryFile is 100% free forever — no paywalls, no tracking. Follow Aung Myo Kyaw on GitHub & LinkedIn."*
- **About Window & Menu Bar**: Direct links to GitHub (`https://github.com/AungMyoKyaw`) and LinkedIn. Never interrupts search, never blocks features, never nags on startup.

---

## 7. CLI Specification (`ef` — Direct / Homebrew Build)

Installed automatically when running `brew install --cask everyfile` via Homebrew's `binary` stanza.
- **Fast Path (IPC)**: Connects to running EveryFile instance via Unix domain socket (`~/Library/Application Support/EveryFile/ipc.sock`) for `< 20ms` responses.
- **Offline Fallback**: `--offline` reads `everyfile.efdb` directly if the GUI app is not running.
- **Flags**:
  - `ef <query>` — prints matching full paths (one per line)
  - `-n, --limit <N>` — cap result count
  - `-s, --sort name|size|dm|dc|path` + `-r, --reverse`
  - `--json` — structured JSON output (`path`, `size`, `dm`, `dc`, `isDir`, `isOffline`)
  - `-0, --print0` — NUL-delimited output for `xargs -0`
  - `--count` — print match count only

---

## 8. Non-Functional Requirements & Release Gates

| Metric | Target (v1.0 Release Gate) | Verification Method |
| :--- | :--- | :--- |
| **Initial Cold Scan (1M files, Apple Silicon APFS)** | `< 15 s` | Automated benchmark suite on synthetic + real volume |
| **Warm Restart (Load `.efdb` + `FSEvents` catch-up)** | `< 500 ms` | Launch-to-interactive instrumentation |
| **Query Latency (p95, 1M–3M files)** | `< 15 ms` | Keystroke-to-`NSTableView` reload benchmark |
| **Resident Memory (1M files)** | `< 120 MB` RSS | Instruments Allocations & `vmmap` audit |
| **Hotkey Window Summon** | `< 20 ms` | Signpost timing from hotkey event to first frame |
| **Offline / Privacy Purity** | `0` background network sockets | Verified via `lsof -i` and Little Snitch |
| **Build & Lint Hygiene** | `0` errors, `0` warnings | Swift 6 strict concurrency + SwiftLint CI gate |

---

## 9. Delivery Milestones & Post-v1 Roadmap

### v1.0 Milestones
1. **M1 — `EveryFileCore` Engine & Benchmarks**: SoA arena, parallel `getattrlistbulk` walker, APFS firmlink canonicalizer, `SF_DATALESS` safety, `FSEvents` live sync, `.efdb` binary snapshot + benchmark suite passing all release gates.
2. **M2 — Query Parser & `ef` CLI**: Complete Everything 1.5 lexer/AST/parallel evaluator, natural sort, Unix domain socket IPC server, and `ef` CLI binary.
3. **M3 — Native AppKit/SwiftUI Dual-Target App**: `NSTableView` dense UI, Filter Bar, Result Omissions, Quick Look preview pane, Menu Bar + Global Hotkey, `DirectVolumeAccessProvider` (FDA) + `SandboxedVolumeAccessProvider` (Security-Scoped Bookmarks), onboarding + Follow CTA.
4. **M4 — Packaging & Dual Release**: Hardened Runtime + Developer ID signing + Apple notarization, DMG build, GitHub Release, `AungMyoKyaw/homebrew-tap` cask (`everyfile.rb`), and Mac App Store submission & App Review pass.

### Post-v1 Roadmap
- **v1.1**: Hybrid `content:` search (optional Spotlight `MDQuery` bridge + on-demand file scan fallback for non-Spotlight paths) and `dupe:` duplicate finder (size + fast partial/full hash).
- **v1.2**: Multi-file batch rename with regex/tokens and full Undo stack; extended property indexing (image dimensions, EXIF, audio/video duration).
- **v2.0**: Public open-source release, optional floating Quick-Find HUD, and local MCP server integration for AI coding agents.
