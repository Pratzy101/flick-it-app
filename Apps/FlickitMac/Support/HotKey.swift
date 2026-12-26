import AppKit
import Carbon.HIToolbox

/// A system-wide keyboard shortcut through Carbon's `RegisterEventHotKey`.
///
/// It needs no Accessibility permission and works inside the App Sandbox. The C callback
/// captures no context: it reads the hot key's numeric ID from the event and looks the action
/// up in a static, main-actor registry.
@MainActor
final class HotKey {
    /// "FLKT". Marks hot keys that belong to Flick-it.
    fileprivate nonisolated static let signature: OSType = 0x464C_4B54

    private static var actions: [UInt32: @MainActor () -> Void] = [:]
    private static var handlerRef: EventHandlerRef?
    private static var nextID: UInt32 = 1

    private let keyCode: UInt32
    private let modifiers: UInt32
    private let id: UInt32
    private let action: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?

    var isRegistered: Bool { hotKeyRef != nil }

    /// - Parameters:
    ///   - keyCode: a virtual key code such as `kVK_ANSI_D`.
    ///   - modifiers: Carbon modifier flags such as `cmdKey | optionKey`.
    init(keyCode: UInt32, modifiers: UInt32, action: @escaping @MainActor () -> Void) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.action = action
        self.id = Self.nextID
        Self.nextID += 1
    }

    /// Control-Option-Command-D, the Show/Hide Desk shortcut.
    static func deskToggle(action: @escaping @MainActor () -> Void) -> HotKey {
        HotKey(
            keyCode: UInt32(kVK_ANSI_D),
            modifiers: UInt32(controlKey | optionKey | cmdKey),
            action: action
        )
    }

    /// Returns false when the shortcut could not be registered, usually because another app
    /// already owns the same key combination.
    @discardableResult
    func register() -> Bool {
        guard hotKeyRef == nil else { return true }
        guard Self.installHandlerIfNeeded() else { return false }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == OSStatus(noErr), let ref else { return false }
        hotKeyRef = ref
        Self.actions[id] = action
        return true
    }

    func unregister() {
        guard let hotKeyRef else { return }
        UnregisterEventHotKey(hotKeyRef)
        self.hotKeyRef = nil
        Self.actions[id] = nil
    }

    fileprivate static func fire(id: UInt32) {
        actions[id]?()
    }

    /// One application-wide handler serves every hot key; it stays installed for the app's life.
    private static func installHandlerIfNeeded() -> Bool {
        if handlerRef != nil { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            flickitHotKeyHandler,
            1,
            &eventType,
            nil,
            &ref
        )
        guard status == OSStatus(noErr), let ref else { return false }
        handlerRef = ref
        return true
    }
}

/// Carbon calls this for every hot-key press in the app. It captures nothing; the action is
/// found by ID on the main actor.
private func flickitHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == OSStatus(noErr), hotKeyID.signature == HotKey.signature else {
        return OSStatus(eventNotHandledErr)
    }
    let id = hotKeyID.id
    Task { @MainActor in
        HotKey.fire(id: id)
    }
    return OSStatus(noErr)
}
