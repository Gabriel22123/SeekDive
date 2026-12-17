import AppKit

// Construct events in memory. No application is selected and no input is sent.
@main @MainActor struct WheelEventTest {
    static func main() throws {
        let point=NSPoint(x:12,y:24)
        for (direction,expected) in [("up",3),("down",-3)] {
            guard let delta=ClickPolicy.wheelDelta(direction),delta==Int32(expected) else {
                preconditionFailure("Missing wheel direction")
            }
            let e=try ClickExecutor.wheelEvent(delta:delta,location:point,windowNumber:51)
            guard let event=NSEvent(cgEvent:e) else {preconditionFailure("Invalid event")}
            precondition(e.type == .scrollWheel && event.windowNumber==51)
            precondition(event.scrollingDeltaX==0 && event.scrollingDeltaY==CGFloat(expected))
            precondition(event.phase.isEmpty && event.momentumPhase.isEmpty)
        }
        for invalid:String? in [nil,"", "return","top","down\nup"] {
            precondition(ClickPolicy.wheelDelta(invalid)==nil)
        }
        for (delta,window) in [(0,51),(4,51),(3,0)] {
            do {
                _=try ClickExecutor.wheelEvent(delta:Int32(delta),location:point,windowNumber:window)
                preconditionFailure("Unsafe wheel event accepted")
            } catch is Issue {}
        }
        print("OK list scrolling constructs one window-bound vertical wheel event, invalid inputs rejected")
    }
}
