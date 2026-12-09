import Foundation

/// Stdio JSON-RPC 2.0 Model Context Protocol (MCP) server (v2.0) exposing EveryFile's
/// sub-15ms instant search, index stats, duplicate finder, and batch rename preview
/// to AI coding agents (Claude Code, Codex, Gemini, Cursor).
public final class MCPServer: Sendable {
    private let snapshotURL: URL

    public init(snapshotURL: URL = SnapshotStore.resolveReadableSnapshotURL()) {
        self.snapshotURL = snapshotURL
    }

    /// Runs the blocking stdio JSON-RPC loop until EOF.
    public func runStdio() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let response = handleRequestLine(trimmed) {
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
            }
        }
    }

    /// Handles a single JSON-RPC 2.0 request line and returns a JSON response string (nil for notifications).
    public func handleRequestLine(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32700, "message": "Parse error"]
            ])
        }

        let id = json["id"]
        guard let method = json["method"] as? String else {
            return nil
        }

        // Notifications have no id
        if id == nil {
            return nil
        }

        let params = json["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [
                        "tools": [:] as [String: Any]
                    ],
                    "serverInfo": [
                        "name": "everyfile-mcp",
                        "version": "1.0.0"
                    ]
                ]
            ])

        case "ping":
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [:] as [String: Any]
            ])

        case "tools/list":
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "tools": Self.makeToolDefinitions()
                ]
            ])

        case "tools/call":
            let toolName = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            let result = executeTool(name: toolName, arguments: args)
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id!,
                "result": result
            ])

        default:
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id!,
                "error": ["code": -32601, "message": "Method not found: \(method)"]
            ])
        }
    }

    private func executeTool(name: String, arguments: [String: Any]) -> [String: Any] {
        switch name {
        case "everyfile_search":
            let query = arguments["query"] as? String ?? ""
            let limit = arguments["limit"] as? Int ?? 50
            let sortStr = (arguments["sort"] as? String ?? "name").lowercased()
            let reverse = arguments["reverse"] as? Bool ?? false
            let caseSensitive = arguments["caseSensitive"] as? Bool ?? false
            let regex = arguments["regex"] as? Bool ?? false
            let matchPath = arguments["matchPath"] as? Bool ?? false

            let sortCol: SortColumn = switch sortStr {
            case "path": .path
            case "size": .size
            case "dm", "modified": .dateModified
            case "dc", "created": .dateCreated
            case "ext", "extension": .fileExtension
            default: .name
            }

            let req = IPCQueryRequest(
                query: query,
                limit: limit,
                sortColumn: sortCol,
                ascending: !reverse,
                caseSensitive: caseSensitive,
                regex: regex,
                matchPath: matchPath
            )

            if let ipcResp = IPCClient.send(request: req) {
                return formatToolJSON(ipcResp)
            }

            do {
                let arena = try SnapshotStore.load(from: snapshotURL)
                let parser = QueryParser()
                let evaluator = QueryEvaluator()
                let ast = parser.parse(query)
                let opts = GlobalSearchOptions(caseSensitive: caseSensitive, regex: regex, matchPath: matchPath)
                let sort = SortSpec(column: sortCol, ascending: !reverse)
                let res = evaluator.search(node: ast, in: arena, options: opts, sort: sort, limit: limit)
                let resolved = res.matches.prefix(limit).map { arena.resolve($0) }
                let resp = IPCQueryResponse(
                    totalIndexed: res.totalIndexed,
                    totalMatched: res.matches.count,
                    elapsedMilliseconds: res.elapsedMilliseconds,
                    entries: resolved
                )
                return formatToolJSON(resp)
            } catch {
                return toolError("EveryFile is not running and no snapshot found at \(snapshotURL.path)")
            }

        case "everyfile_stats":
            do {
                let arena = try SnapshotStore.load(from: snapshotURL)
                let payload: [String: Any] = [
                    "totalIndexed": arena.count,
                    "estimatedMemoryMB": Double(arena.estimatedMemoryBytes) / (1024.0 * 1024.0),
                    "volumes": arena.volumes.map { ["name": $0.name, "rootPath": $0.rootPath, "isOnline": $0.isOnline] },
                    "snapshotPath": snapshotURL.path
                ]
                return toolText(encodeJSON(payload) ?? "{}")
            } catch {
                return toolError("No snapshot found at \(snapshotURL.path)")
            }

        case "everyfile_duplicates":
            let modeStr = (arguments["mode"] as? String ?? "size").lowercased()
            let limit = arguments["limit"] as? Int ?? 25
            let minBytes = UInt64(arguments["minBytes"] as? Int ?? 1)
            let mode = DuplicateMode(rawValue: modeStr) ?? .size
            do {
                let arena = try SnapshotStore.load(from: snapshotURL)
                let finder = DuplicateFinder()
                let groups = Array(finder.findGroups(in: arena, mode: mode, minFileSize: minBytes).prefix(limit))
                return formatToolJSON(groups)
            } catch {
                return toolError("No snapshot found at \(snapshotURL.path)")
            }

        case "everyfile_batch_rename_preview":
            let paths = arguments["paths"] as? [String] ?? []
            let findPattern = arguments["findPattern"] as? String ?? ""
            let replaceTemplate = arguments["replaceTemplate"] as? String ?? "{name}{ext}"
            let useRegex = arguments["useRegex"] as? Bool ?? false
            let caseSensitive = arguments["caseSensitive"] as? Bool ?? false
            let startNumber = arguments["startNumber"] as? Int ?? 1

            let renamer = BatchRenamer()
            let spec = BatchRenameSpec(
                findPattern: findPattern,
                replaceTemplate: replaceTemplate,
                useRegex: useRegex,
                caseSensitive: caseSensitive,
                startNumber: startNumber
            )
            let preview = renamer.preview(paths: paths, spec: spec)
            return formatToolJSON(preview)

        default:
            return toolError("Unknown tool: \(name)")
        }
    }

    private func formatToolJSON<T: Encodable>(_ value: T) -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            return toolText(str)
        }
        return toolError("Encoding failed")
    }

    private func toolText(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": false]
    }

    private func toolError(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }

    private func encodeJSON(_ obj: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func makeToolDefinitions() -> [[String: Any]] { [
        [
            "name": "everyfile_search",
            "description": "Instant sub-15ms macOS file search using Voidtools Everything 1.5 syntax (ext:, size:, dm:, dc:, regex:, path:, folder:, file:, content:, dupe:, width:, height:, duration:, boolean AND/OR/!).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Everything 1.5 search query"],
                    "limit": ["type": "integer", "description": "Max results to return (default 50)"],
                    "sort": ["type": "string", "description": "Sort column: name, path, size, dm, dc, ext"],
                    "reverse": ["type": "boolean", "description": "Reverse sort order"],
                    "caseSensitive": ["type": "boolean"],
                    "regex": ["type": "boolean"],
                    "matchPath": ["type": "boolean"]
                ],
                "required": ["query"]
            ]
        ],
        [
            "name": "everyfile_stats",
            "description": "Returns EveryFile index statistics (indexed file count, volumes, memory footprint).",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any]
            ]
        ],
        [
            "name": "everyfile_duplicates",
            "description": "Finds duplicate files by name, size, or full streaming SHA-256 hash without hydrating iCloud dataless files.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "mode": ["type": "string", "enum": ["name", "size", "sha256"]],
                    "minBytes": ["type": "integer"],
                    "limit": ["type": "integer"]
                ]
            ]
        ],
        [
            "name": "everyfile_batch_rename_preview",
            "description": "Generates a safe dry-run preview of regex/token batch file renames with collision detection.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "paths": ["type": "array", "items": ["type": "string"]],
                    "findPattern": ["type": "string"],
                    "replaceTemplate": ["type": "string"],
                    "useRegex": ["type": "boolean"],
                    "caseSensitive": ["type": "boolean"],
                    "startNumber": ["type": "integer"]
                ],
                "required": ["paths", "replaceTemplate"]
            ]
        ]
    ] }
}
