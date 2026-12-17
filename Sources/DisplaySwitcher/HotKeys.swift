import AppKit
import Carbon.HIToolbox

/// Registers global shortcuts. Returns the indices of the bindings the system refused
/// (another app or the system already uses that shortcut).
protocol HotKeyRegistering: AnyObject {
    func register(_ bindings: [(HotKey, () -> Void)]) -> Set<Int>
}

/// Global hotkeys via Carbon's RegisterEventHotKey (no Accessibility permission required).
final class HotKeyCenter: HotKeyRegistering {
    static let shared = HotKeyCenter()
    static let signature = OSType(0x4453_5754) // 'DSWT'

    // One Carbon handler per application. Never reuse an index as an event ID after rebinding.
    private static var installed = false
    private static var nextID: UInt32 = 0
    private static var actions: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    var registeredID: UInt32? { refs.keys.first }

    deinit { unregister() }

    private func unregister() {
        for (id, ref) in refs {
            Self.actions[id] = nil
            let status = UnregisterEventHotKey(ref)
            if status != noErr { DDCDevice.log.error("Shortcut removal failed: \(status)") }
        }
        refs.removeAll()
    }

    @discardableResult
    func register(_ bindings: [(HotKey, () -> Void)]) -> Set<Int> {
        unregister()
        guard !bindings.isEmpty, let target = GetApplicationEventTarget(),
              Self.installHandler(on: target) else { return Set(bindings.indices) }
        var refused: Set<Int> = []
        for (index, binding) in bindings.enumerated() {
            Self.nextID &+= 1
            let id = EventHotKeyID(signature: Self.signature, id: Self.nextID)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(binding.0.keyCode, binding.0.carbonModifiers, id, target, 0, &ref)
            if status == noErr, let ref {
                refs[id.id] = ref
                Self.actions[id.id] = binding.1
            } else {
                refused.insert(index)
                DDCDevice.log.notice("Shortcut \(binding.0.label, privacy: .public) refused: \(status, privacy: .public)")
            }
        }
        return refused
    }

    private static func installHandler(on target: EventTargetRef) -> Bool {
        if installed { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        installed = InstallEventHandler(target, { _, event, _ in
            var key = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                  nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == HotKeyCenter.signature else { return OSStatus(eventNotHandledErr) }
            let id = key.id
            if Thread.isMainThread { HotKeyCenter.actions[id]?() }
            else { DispatchQueue.main.async { HotKeyCenter.actions[id]?() } }
            return noErr
        }, 1, &spec, nil, nil) == noErr
        return installed
    }

    // MARK: Recording helpers

    static func hotKey(from event: NSEvent) -> HotKey? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var carbon: UInt32 = 0
        var label = ""
        if flags.contains(.control) { carbon |= UInt32(controlKey); label += "⌃" }
        if flags.contains(.option) { carbon |= UInt32(optionKey); label += "⌥" }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey); label += "⇧" }
        if flags.contains(.command) { carbon |= UInt32(cmdKey); label += "⌘" }
        let keyCode = UInt32(event.keyCode)
        let isFunctionKey = specialKeyNames[keyCode]?.hasPrefix("F") == true
        // Require a modifier so plain typing is never swallowed (function keys excepted).
        guard carbon != 0 || isFunctionKey else { return nil }
        label += specialKeyNames[keyCode] ?? (event.charactersIgnoringModifiers ?? "?").uppercased()
        return HotKey(keyCode: keyCode, carbonModifiers: carbon, label: label)
    }

    /// Saved in English in the label; `HotKey.shownLabel` translates it.
    static let spaceName = "Space"

    private static let specialKeyNames: [UInt32: String] = [
        UInt32(kVK_Return): "↩", UInt32(kVK_Tab): "⇥", UInt32(kVK_Space): spaceName, UInt32(kVK_Delete): "⌫",
        UInt32(kVK_Escape): "⎋", UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓", UInt32(kVK_Home): "↖", UInt32(kVK_End): "↘",
        UInt32(kVK_PageUp): "⇞", UInt32(kVK_PageDown): "⇟", UInt32(kVK_ForwardDelete): "⌦",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15", UInt32(kVK_F16): "F16",
        UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18", UInt32(kVK_F19): "F19",
    ]
}
