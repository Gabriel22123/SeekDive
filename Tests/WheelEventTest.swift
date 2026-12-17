import AppKit

// Construct events in memory. No application is selected and no input is sent.
@main @MainActor struct WheelEventTest {
    private static func listBudget() {
        let window=CGRect(x:0,y:0,width:1000,height:800)
        let cell=CGRect(x:111,y:111,width:10,height:8)
        var rows=Array(repeating:(rank:3,box:Optional(cell),length:25),count:180)
        rows += [(0,nil,25),(1,cell,25),(3,CGRect(x:900,y:720,width:10,height:8),25)]
        // A single visible member and its clipped sibling must not get a turn.
        var groups=[0:1,rows.count:1]
        rows.append((3,CGRect(x:1200,y:110,width:10,height:8),25))
        let start=rows.count
        for column in 0..<2 {
            for y in (0..<8).reversed() {
                groups[rows.count]=column+2
                rows.append((3,CGRect(x:120+column*40,y:110+y*10,width:10,height:8),25))
            }
        }
        func sampled(_ budget:Int)->[Int] {
            let indices=MacControls.observationIndices(rows,in:window,budget:budget,listGroups:groups)
            precondition(indices.prefix(2).elementsEqual([180,181]) && indices.contains(182))
            precondition(Set(indices).count==indices.count && indices.count*25<=budget)
            return indices.filter{$0>=start}.map{$0-start}
        }
        precondition(sampled(1600)==Array(0..<16))
        // Four reserved rows. Select the top two in each list, and emit in AX order.
        precondition(sampled(400)==[6,7,14,15])
        precondition(sampled(399)==[6,7,15])
        print("OK visible lists share a bounded reserve in a crowded cell, with field and grid coverage")
    }

    static func main() throws {
        listBudget()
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
