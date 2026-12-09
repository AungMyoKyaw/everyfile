# EveryFile — Repository Agent Instructions

- **Stack**: Pure Swift 6 (strict concurrency), AppKit (`NSTableView`, `NSWindow`, `NSPanel`, `QLPreviewView`) + SwiftUI, macOS 15.0+ Universal (`arm64 x86_64`).
- **Targets**:
  - `EveryFileCore` (SPM library)
  - `ef` (`EveryFileCLI` executable + `ef mcp` stdio MCP server)
  - `EveryFile` (Unified App Sandboxed XcodeGen app target for both Mac App Store & Homebrew Cask / DMG — Security-Scoped Bookmarks, zero network entitlement)
  - `EveryFileUITests` (XCUITest + `performAccessibilityAudit()` + `XCTApplicationLaunchMetric`)
- **Quality Gates**: Zero errors, zero compiler warnings. Run `swift test -c release`, `xcodegen generate`, and `xcodebuild -scheme EveryFile` after any edit.
- **Safety Invariants**:
  - Never hydrate `SF_DATALESS` (`0x40000000`) iCloud files during indexing, content search, hashing, or media property reads.
  - Keep App Sandbox strictly clean (zero network entitlement, user-selected folders/drives via `NSOpenPanel` + Security-Scoped Bookmarks).
