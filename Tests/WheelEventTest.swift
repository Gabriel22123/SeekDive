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
        let row=CGRect(x:10,y:40,width:36,height:12)
        var samples=[CGPoint]()
        let hit=ClickExecutor.wheelAnchor(in:row){ point -> Int? in
            samples.append(point)
            return point.y<row.midY ? 17:nil
        }
        precondition(hit?.1==17 && hit?.0==samples.last && samples.count==4)
        precondition(samples.allSatisfy{row.contains($0)})
        let miss=ClickExecutor.wheelAnchor(in:row){ point -> Int? in
            precondition(row.contains(point))
            return nil
        }
        precondition(miss==nil)
        samples.removeAll()
        do {
            _=try ClickExecutor.wheelAnchor(in:row){ point -> Int? in
                samples.append(point)
                throw Issue("window changed")
            }
            preconditionFailure("An unsafe hit must abort probing")
        } catch is Issue {}
        precondition(samples.count==1)
        for invalid in [CGRect.zero,.infinite,.null] {
            let point=ClickExecutor.wheelAnchor(in:invalid){ _ in 1 }
            precondition(point==nil)
        }
        print("OK scroll probes stay in the clipped item, stop on a match and abort on unsafe hits")
    }
}
