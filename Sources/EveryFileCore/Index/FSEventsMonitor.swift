import CoreServices
import Foundation

public struct FSEventBatch: Sendable {
    public struct Event: Sendable {
        public let path: String
        public let flags: UInt32
        public let eventId: UInt64

        public var mustScanSubDirs: Bool {
            (flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs)) != 0
        }
        public var itemRemoved: Bool {
            (flags & UInt32(kFSEventStreamEventFlagItemRemoved)) != 0
        }
        public var itemCreated: Bool {
            (flags & UInt32(kFSEventStreamEventFlagItemCreated)) != 0
        }
        public var itemRenamed: Bool {
            (flags & UInt32(kFSEventStreamEventFlagItemRenamed)) != 0
        }
        public var itemModified: Bool {
            (flags & UInt32(kFSEventStreamEventFlagItemModified)) != 0
        }
        public var isHistoryDone: Bool {
            (flags & UInt32(kFSEventStreamEventFlagHistoryDone)) != 0
        }
    }

    public let events: [Event]
    public let latestEventId: UInt64
}

/// Real-time macOS `FSEvents` stream wrapper with persistent `FSEventStreamEventId` replay.
public final class FSEventsMonitor: @unchecked Sendable {
    private var streamRef: FSEventStreamRef?
    private let queue: DispatchQueue
    private let onBatch: @Sendable (FSEventBatch) -> Void
    private let paths: [String]
    private let sinceEventId: FSEventStreamEventId

    public init(
        paths: [String],
        sinceEventId: UInt64 = UInt64(kFSEventStreamEventIdSinceNow),
        onBatch: @escaping @Sendable (FSEventBatch) -> Void
    ) {
        self.paths = paths
        self.sinceEventId = sinceEventId == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : sinceEventId
        self.onBatch = onBatch
        self.queue = DispatchQueue(label: "com.aungmyokyaw.everyfile.fsevents", qos: .utility)
    }

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        guard streamRef == nil, !paths.isEmpty else { return false }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientInfo, numEvents, eventPaths, eventFlags, eventIds in
            guard let clientInfo else { return }
            let monitor = Unmanaged<FSEventsMonitor>.fromOpaque(clientInfo).takeUnretainedValue()
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            let count = Int(numEvents)
            var items: [FSEventBatch.Event] = []
            items.reserveCapacity(count)
            var maxId: UInt64 = 0

            for i in 0..<count {
                guard let rawStr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
                let path = Unmanaged<CFString>.fromOpaque(rawStr).takeUnretainedValue() as String
                let flags = eventFlags[i]
                let eid = eventIds[i]
                if eid > maxId { maxId = eid }
                items.append(FSEventBatch.Event(path: path, flags: flags, eventId: eid))
            }

            if !items.isEmpty {
                monitor.onBatch(FSEventBatch(events: items, latestEventId: maxId))
            }
        }

        let createFlags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            sinceEventId,
            0.15,
            createFlags
        ) else {
            return false
        }

        streamRef = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        return FSEventStreamStart(stream)
    }

    public func stop() {
        guard let stream = streamRef else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        streamRef = nil
    }

    public static func currentEventId() -> UInt64 {
        UInt64(FSEventsGetCurrentEventId())
    }
}
