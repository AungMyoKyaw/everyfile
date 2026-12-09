import Carbon
import Foundation

/// Registers system-wide global hotkeys via Carbon `RegisterEventHotKey` (no Accessibility permission required).
@MainActor
final class GlobalHotKey {
    private nonisolated(unsafe) var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private var handlers: [UInt32: @MainActor () -> Void] = [:]

    init(onTrigger: @escaping @MainActor () -> Void) {
        self.handlers[1] = onTrigger
    }

    deinit {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    func registerDefault() {
        installHandlerIfNeeded()
        register(id: 1, keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
    }

    func registerQuickFindHUD(onTrigger: @escaping @MainActor () -> Void) {
        handlers[2] = onTrigger
        installHandlerIfNeeded()
        register(id: 2, keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | cmdKey))
    }

    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        if let existing = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(existing)
        }
        let hotKeyID = EventHotKeyID(signature: OSType(0x4556_464C), id: id) // "EVFL"
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[id] = ref
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard status == noErr else { return noErr }
                let id = hkID.id
                let instance = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    instance.handlers[id]?()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
    }
}
