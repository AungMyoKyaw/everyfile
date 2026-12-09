import Darwin
import Foundation

public struct IPCQueryRequest: Codable, Sendable {
    public let query: String
    public let limit: Int?
    public let sortColumn: SortColumn
    public let ascending: Bool
    public let caseSensitive: Bool
    public let regex: Bool
    public let matchPath: Bool

    public init(
        query: String,
        limit: Int? = nil,
        sortColumn: SortColumn = .name,
        ascending: Bool = true,
        caseSensitive: Bool = false,
        regex: Bool = false,
        matchPath: Bool = false
    ) {
        self.query = query
        self.limit = limit
        self.sortColumn = sortColumn
        self.ascending = ascending
        self.caseSensitive = caseSensitive
        self.regex = regex
        self.matchPath = matchPath
    }
}

public struct IPCQueryResponse: Codable, Sendable {
    public let totalIndexed: Int
    public let totalMatched: Int
    public let elapsedMilliseconds: Double
    public let entries: [ResolvedEntry]

    public init(
        totalIndexed: Int,
        totalMatched: Int,
        elapsedMilliseconds: Double,
        entries: [ResolvedEntry]
    ) {
        self.totalIndexed = totalIndexed
        self.totalMatched = totalMatched
        self.elapsedMilliseconds = elapsedMilliseconds
        self.entries = entries
    }
}

/// Local Unix domain socket IPC server so the `ef` CLI queries the warm GUI index in < 20ms.
public final class IPCServer: @unchecked Sendable {
    public static var defaultSocketPath: String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("EveryFile", isDirectory: true)
            .appendingPathComponent("ipc.sock")
            .path
    }

    private let socketPath: String
    private let indexManager: IndexManager
    private var listenFD: Int32 = -1
    private var acceptQueue = DispatchQueue(label: "com.aungmyokyaw.everyfile.ipc", qos: .userInitiated)
    private var isRunning = false

    public init(socketPath: String = defaultSocketPath, indexManager: IndexManager) {
        self.socketPath = socketPath
        self.indexManager = indexManager
    }

    deinit {
        stop()
    }

    public func start() throws {
        guard !isRunning else { return }
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = socketPath.withCString { cstr in
            strncpy(&addr.sun_path.0, cstr, maxLen - 1)
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        guard listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }

        listenFD = fd
        isRunning = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        isRunning = false
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        unlink(socketPath)
    }

    private func acceptLoop() {
        while isRunning && listenFD >= 0 {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(listenFD, sa, &len)
                }
            }
            if clientFD < 0 {
                if !isRunning { break }
                continue
            }
            handleClient(fd: clientFD)
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            reqData.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(10) { break } // newline-delimited JSON
        }

        guard let req = try? JSONDecoder().decode(IPCQueryRequest.self, from: reqData) else {
            return
        }

        let opts = GlobalSearchOptions(
            caseSensitive: req.caseSensitive,
            regex: req.regex,
            matchPath: req.matchPath
        )
        let sort = SortSpec(column: req.sortColumn, ascending: req.ascending)
        let response = indexManager.search(query: req.query, options: opts, sort: sort, limit: req.limit)
        let slice = response.matches.prefix(req.limit ?? min(response.matches.count, 10_000))
        let entries = indexManager.resolveBatch(slice)

        let payload = IPCQueryResponse(
            totalIndexed: response.totalIndexed,
            totalMatched: response.matches.count,
            elapsedMilliseconds: response.elapsedMilliseconds,
            entries: entries
        )

        if var encoded = try? JSONEncoder().encode(payload) {
            encoded.append(10)
            encoded.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < encoded.count {
                    let w = write(fd, base.advanced(by: written), encoded.count - written)
                    if w <= 0 { break }
                    written += w
                }
            }
        }
    }
}

public enum IPCClient {
    public static func send(
        request: IPCQueryRequest,
        socketPath: String = IPCServer.defaultSocketPath
    ) -> IPCQueryResponse? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = socketPath.withCString { cstr in
            strncpy(&addr.sun_path.0, cstr, maxLen - 1)
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else { return nil }

        guard var encoded = try? JSONEncoder().encode(request) else { return nil }
        encoded.append(10)
        encoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(fd, base, encoded.count)
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buf[0..<n])
        }

        return try? JSONDecoder().decode(IPCQueryResponse.self, from: responseData)
    }
}
