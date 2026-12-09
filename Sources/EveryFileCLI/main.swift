import EveryFileCore
import Foundation

struct CLIArgs {
    var queryParts: [String] = []
    var limit: Int?
    var sortColumn: SortColumn = .name
    var reverse: Bool = false
    var jsonOutput: Bool = false
    var nullDelimited: Bool = false
    var countOnly: Bool = false
    var offline: Bool = false
    var caseSensitive: Bool = false
    var regex: Bool = false
    var matchPath: Bool = false
    var showHelp: Bool = false
    var showVersion: Bool = false
    var mcpMode: Bool = false
    var dupeMode: DuplicateMode?
}

func parseArgs(_ args: [String]) -> CLIArgs {
    var parsed = CLIArgs()
    var i = 1
    if i < args.count && args[i] == "mcp" {
        parsed.mcpMode = true
        return parsed
    }
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            parsed.showHelp = true
        case "-v", "--version":
            parsed.showVersion = true
        case "-n", "--limit":
            i += 1
            if i < args.count { parsed.limit = Int(args[i]) }
        case "-s", "--sort":
            i += 1
            if i < args.count {
                switch args[i].lowercased() {
                case "name": parsed.sortColumn = .name
                case "path": parsed.sortColumn = .path
                case "size": parsed.sortColumn = .size
                case "dm", "modified": parsed.sortColumn = .dateModified
                case "dc", "created": parsed.sortColumn = .dateCreated
                case "ext", "extension": parsed.sortColumn = .fileExtension
                default: break
                }
            }
        case "-r", "--reverse":
            parsed.reverse = true
        case "--json":
            parsed.jsonOutput = true
        case "-0", "--print0":
            parsed.nullDelimited = true
        case "--count":
            parsed.countOnly = true
        case "--offline":
            parsed.offline = true
        case "-c", "--case":
            parsed.caseSensitive = true
        case "--regex":
            parsed.regex = true
        case "-p", "--path":
            parsed.matchPath = true
        case "--dupe":
            i += 1
            if i < args.count {
                parsed.dupeMode = DuplicateMode(rawValue: args[i].lowercased()) ?? .sha256
            } else {
                parsed.dupeMode = .sha256
            }
        default:
            parsed.queryParts.append(arg)
        }
        i += 1
    }
    return parsed
}

func printUsage() {
    print("""
    ef — EveryFile CLI (Voidtools Everything-compatible instant search for macOS)

    USAGE:
      ef [OPTIONS] <query...>
      ef mcp                     Start stdio JSON-RPC 2.0 MCP server for AI agents

    OPTIONS:
      -n, --limit <N>            Limit number of returned results
      -s, --sort <col>           Sort by: name, path, size, dm, dc, ext (default: name)
      -r, --reverse              Reverse sort order
      -c, --case                 Case-sensitive search
      -p, --path                 Match full path
          --regex                Enable regular expression mode
          --dupe <name|size|sha256>  List duplicate file groups
          --json                 Emit JSON output
      -0, --print0               Separate paths with NUL byte (for xargs -0)
          --count                Print match count only
          --offline              Read everyfile.efdb directly without IPC
      -v, --version              Print version
      -h, --help                 Show this help

    EXAMPLES:
      ef ext:swift ViewController
      ef "size:>50mb dm:7d" -s size -r -n 20
      ef "ext:pdf <invoice | receipt> !draft" --json
      ef "ext:png width:>1920"
      ef --dupe sha256 --json
      ef mcp
    """)
}

let args = parseArgs(CommandLine.arguments)
if args.mcpMode {
    MCPServer().runStdio()
    exit(0)
}
if args.showHelp {
    printUsage()
    exit(0)
}
if args.showVersion {
    print("ef (EveryFile CLI) 1.0.0")
    exit(0)
}

if let dupeMode = args.dupeMode {
    do {
        let arena = try SnapshotStore.load(from: SnapshotStore.resolveReadableSnapshotURL())
        let groups = Array(DuplicateFinder().findGroups(in: arena, mode: dupeMode).prefix(args.limit ?? 100))
        if args.jsonOutput {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(groups), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
        } else {
            for g in groups {
                print("=== Group [\(g.key)] (\(g.entries.count) files, \(g.wastedBytes) wasted bytes) ===")
                for e in g.entries {
                    print("  \(e.fullPath)")
                }
            }
        }
        exit(0)
    } catch {
        fputs("ef: no offline snapshot found at \(SnapshotStore.defaultSnapshotURL.path)\n", stderr)
        exit(1)
    }
}

let queryString = args.queryParts.joined(separator: " ")

func emit(response: IPCQueryResponse, args: CLIArgs) {
    if args.countOnly {
        print(response.totalMatched)
        return
    }
    if args.jsonOutput {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(response), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        return
    }
    let sep = args.nullDelimited ? "\0" : "\n"
    for entry in response.entries {
        FileHandle.standardOutput.write(Data((entry.fullPath + sep).utf8))
    }
}

let req = IPCQueryRequest(
    query: queryString,
    limit: args.limit,
    sortColumn: args.sortColumn,
    ascending: !args.reverse,
    caseSensitive: args.caseSensitive,
    regex: args.regex,
    matchPath: args.matchPath
)

if !args.offline, let ipcResp = IPCClient.send(request: req) {
    emit(response: ipcResp, args: args)
    exit(0)
}

// Offline fallback via everyfile.efdb
do {
    let arena = try SnapshotStore.load(from: SnapshotStore.resolveReadableSnapshotURL())
    let parser = QueryParser()
    let evaluator = QueryEvaluator()
    let ast = parser.parse(queryString)
    let opts = GlobalSearchOptions(
        caseSensitive: args.caseSensitive,
        regex: args.regex,
        matchPath: args.matchPath
    )
    let sort = SortSpec(column: args.sortColumn, ascending: !args.reverse)
    let res = evaluator.search(node: ast, in: arena, options: opts, sort: sort, limit: args.limit)
    let slice = res.matches.prefix(args.limit ?? res.matches.count)
    let resolved = slice.map { arena.resolve($0) }
    emit(
        response: IPCQueryResponse(
            totalIndexed: res.totalIndexed,
            totalMatched: res.matches.count,
            elapsedMilliseconds: res.elapsedMilliseconds,
            entries: resolved
        ),
        args: args
    )
} catch {
    fputs("ef: EveryFile is not running and no offline snapshot was found at \(SnapshotStore.defaultSnapshotURL.path)\n", stderr)
    exit(1)
}
