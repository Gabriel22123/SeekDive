import Carbon
import Foundation

// A scoped Carbon shortcut, without a keyboard event tap.
@MainActor final class StopKey {
    nonisolated let number:UInt32
    init(wake:Bool=false){number=wake ? 2 : 1}
    private var hotkey: EventHotKeyRef?
    private var listener: EventHandlerRef?
    private var handler: (() -> Void)?
    func register(_ stop: @escaping () -> Void) -> Bool {
        remove()
        var event=EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        let installed=InstallEventHandler(GetApplicationEventTarget(),{ _, event, ref in
            guard let event,let ref else {return OSStatus(eventNotHandledErr)}
            var key=EventHotKeyID()
            guard GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),nil,
                                     MemoryLayout<EventHotKeyID>.size,nil,&key)==noErr,
                  key.signature==0x534B4456 else {return OSStatus(eventNotHandledErr)}
            let instance=Unmanaged<StopKey>.fromOpaque(ref).takeUnretainedValue()
            guard key.id==instance.number else {return OSStatus(eventNotHandledErr)}
            MainActor.assumeIsolated { instance.handler?() }
            return noErr
        },1,&event,Unmanaged.passUnretained(self).toOpaque(),&listener)
        guard installed==noErr else {return false}
        let id=EventHotKeyID(signature:0x534B4456,id:number)
        guard RegisterEventHotKey(UInt32(number==1 ? kVK_ANSI_Period : kVK_Space),UInt32(controlKey|shiftKey),id,GetApplicationEventTarget(),0,&hotkey)==noErr
        else {remove();return false}
        handler=stop
        return true
    }
    func remove() {
        handler=nil
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey=nil }
        if let listener { RemoveEventHandler(listener); self.listener=nil }
    }
}
