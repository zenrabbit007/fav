import Carbon.HIToolbox
import Foundation

/// System-wide hotkey via Carbon, no accessibility permission required.
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    var onTrigger: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var installed = false

    func install(
        keyCode: UInt32 = UInt32(kVK_Space),
        modifiers: UInt32 = UInt32(cmdKey | optionKey)
    ) {
        if !installed {
            var spec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let callback: EventHandlerUPP = { _, event, _ in
                var identifier = EventHotKeyID()
                GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &identifier
                )
                DispatchQueue.main.async { HotKeyCenter.shared.onTrigger?() }
                return noErr
            }
            InstallEventHandler(
                GetApplicationEventTarget(), callback, 1, &spec, nil, &handlerRef
            )
            installed = true
        }
        let identifier = EventHotKeyID(signature: OSType(0x4641_5631), id: 1)  // 'FAV1'
        let status = RegisterEventHotKey(
            keyCode, modifiers, identifier, GetApplicationEventTarget(), 0, &hotKeyRef
        )
        favLog("hotkey registration status=\(status) (0 = ok)")
    }
}
