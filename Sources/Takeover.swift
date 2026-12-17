import CoreGraphics
import Foundation

// Poll hardware event timestamps. Keep a pointer origin in memory while armed
// to distinguish deliberate movement from jitter. Never log coordinates or keys.
final class Takeover: @unchecked Sendable {
    private static let immediate:[CGEventType]=[
        .keyDown,.leftMouseDown,.rightMouseDown,.otherMouseDown,
        .leftMouseDragged,.rightMouseDragged,.otherMouseDragged,.scrollWheel
    ]
    // A release after approving a step shouldn't immediately pause that step.
    // While paused, even releases and sub-threshold motion reset the idle clock.
    private static let allInput=immediate + [
        .mouseMoved,.leftMouseUp,.rightMouseUp,.otherMouseUp,.keyUp,.flagsChanged
    ]
    private static let movementThreshold:CGFloat=14
    private let lock=NSLock()
    private var task:DispatchSourceTimer?
    private var state=0
    private var generation=0
    private var armedAt=0.0
    private var origin:CGPoint?
    private var lastPointerCheck=0.0
    private let latest: @Sendable ([CGEventType])->Double
    private let pointer: @Sendable ()->CGPoint?
    private var onTrip:(@Sendable (Double)->Void)?
    private static func hardwareTimestamp(_ types:[CGEventType]) -> Double {
        let sampledAt=now()
        // A stationary drag or held modifier is still a user interaction,
        // even when no new HID event has arrived during the quiet interval.
        if types.contains(.flagsChanged) {
            let flags=CGEventSource.flagsState(.hidSystemState)
            if !flags.intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift]).isEmpty ||
                [CGMouseButton.left,.right,.center].contains(where:{CGEventSource.buttonState(.hidSystemState,button:$0)}) {
                return sampledAt
            }
        }
        let age=types.map{ CGEventSource.secondsSinceLastEventType(.hidSystemState,eventType:$0) }.min() ?? .infinity
        return sampledAt-age*1000
    }
    static func mostRecentInput() -> Double {hardwareTimestamp(allInput)}
    init(latest:@escaping @Sendable ([CGEventType])->Double={Takeover.hardwareTimestamp($0)},
         pointer:@escaping @Sendable ()->CGPoint?={CGEvent(source:nil)?.location}) {
        self.latest=latest
        self.pointer=pointer
    }
    convenience init(input:@escaping @Sendable ()->Double) {
        // The original injected clock represents immediate input only.
        self.init(latest:{$0.contains(.keyDown) ? input() : 0},pointer:{nil})
    }
    // Observe only the beginning and end of the first model look-up. A pure
    // answer can complete while the user types a follow-up. A desktop change
    // must instead yield if the user took control during that look-up.
    struct Baseline {
        fileprivate let start:Double
        fileprivate let point:CGPoint?
    }
    func baseline() -> Baseline {Baseline(start:now(),point:pointer())}
    func interacted(since mark:Baseline) -> Bool {
        if latest(Self.immediate)>mark.start {return true}
        guard latest([.mouseMoved])>mark.start else {return false}
        guard let first=mark.point,let last=pointer() else {return true}
        return hypot(last.x-first.x,last.y-first.y)>=Self.movementThreshold
    }
    var idleMS:Double {max(0,now()-latest(Self.allInput))}
    var tripped:Bool {lock.withLock {state==2}}
    func arm(onTrip:@escaping @Sendable (Double)->Void) {
        disarm()
        let timer=DispatchSource.makeTimerSource(queue:DispatchQueue.global(qos:.userInteractive))
        let id=lock.withLock { () -> Int in
            self.onTrip=onTrip; task=timer; armedAt=now(); state=1
            origin=pointer();lastPointerCheck=armedAt
            return generation
        }
        timer.schedule(deadline:.now(),repeating:.milliseconds(8),leeway:.milliseconds(1))
        timer.setEventHandler { [weak self] in self?.check(id) }
        timer.resume()
    }
    private func check(_ id:Int) {
        var stamp=0.0
        let callback=lock.withLock { () -> (@Sendable (Double)->Void)? in
            guard id==generation,state==1 else {return nil}
            stamp=latest(Self.immediate)
            if stamp<=armedAt {
                stamp=latest([.mouseMoved])
                guard stamp>lastPointerCheck else {return nil}
                lastPointerCheck=now()
                // Use displacement, not path length. Repeated tiny tremors
                // shouldn't accumulate. Missing position data fails closed.
                if let origin,let point=pointer(),
                   hypot(point.x-origin.x,point.y-origin.y)<Self.movementThreshold {return nil}
            }
            origin=nil
            state=2
            return onTrip
        }
        callback?(max(0,now()-stamp))
    }
    func disarm() {
        lock.withLock {
            generation+=1;task?.cancel();task=nil;onTrip=nil;state=0;origin=nil
        }
    }
    func guardDispatch() throws {
        try Task.checkCancellation()
        check(lock.withLock {generation})
        if tripped {throw Issue("已让出控制，暂停发送新动作。")}
    }
    deinit {task?.cancel()}
}
