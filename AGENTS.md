# EveryFile — Repository Agent Instructions

- **Stack**: Pure Swift 6 (strict concurrency), AppKit (`NSTableView`, `NSWindow`, `NSPanel`, `QLPreviewView`) + SwiftUI, macOS 15.0+ Universal (`arm64 x86_64`).
- **Targets**:
  - `EveryFileCore` (SPM library)
  - `ef` (`EveryFileCLI` executable + `ef mcp` stdio MCP server)
  - `EveryFileDirect` (XcodeGen app target — non-sandboxed, FDA, IPC, bundled `ef`)
  - `EveryFileMAS` (XcodeGen app target — App Sandbox, `-DAPP_STORE`, zero Direct/Homebrew references)
  - `EveryFileUITests` (XCUITest + `performAccessibilityAudit()` + `XCTApplicationLaunchMetric`)
- **Quality Gates**: Zero errors, zero compiler warnings. Run `swift test -c release`, `xcodegen generate`, and `xcodebuild` for both `EveryFileDirect` and `EveryFileMAS` after any edit.
- **Safety Invariants**:
  - Never hydrate `SF_DATALESS` (`0x40000000`) iCloud files during indexing, content search, hashing, or media property reads.
  - Never mention or link to Direct/Homebrew builds when `#if APP_STORE` is active.
