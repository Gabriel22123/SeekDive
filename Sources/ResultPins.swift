import AppKit
import SwiftUI

// Pick a free slot for each new result. Existing cards, including ones the
// user has moved, stay put. All coordinates are in global screen points.
struct PinLayout {
    static let limit=3
    static let gap:CGFloat=12
    static let header:CGFloat=48
    static let inset:CGFloat=15
    let area:NSRect
    let avoiding:NSRect?
    let width:CGFloat
    let heightLimit:CGFloat

    init?(visible:NSRect,avoiding:NSRect?,preferredWidth:CGFloat) {
        let area=visible.insetBy(dx:16,dy:16)
        guard area.width>=236,area.height>=330 else {return nil}
        self.area=area
        self.avoiding=avoiding.flatMap {area.intersects($0) ? $0 : nil}
        var width=min(preferredWidth,area.width)
        if let main=self.avoiding {
            let side=max(area.maxX-main.maxX,main.minX-area.minX)-Self.gap
            if side>=260 {width=min(width,side)}
        }
        self.width=floor(width)
        heightLimit=min(360,floor((area.height-Self.gap*CGFloat(Self.limit-1))/CGFloat(Self.limit)))
    }

    func frame(height:CGFloat,occupied:[NSRect]) -> NSRect {
        let h=min(heightLimit,ceil(height))
        let cards=occupied.filter(area.intersects).map{$0.insetBy(dx:-Self.gap,dy:-Self.gap)}
        let main=avoiding?.insetBy(dx:-Self.gap,dy:-Self.gap) ?? .null
        let edges=main.isNull ? cards : cards+[main]
        let right=area.maxX-width,top=area.maxY-h
        let xs=[right,area.minX]+edges.flatMap{[$0.minX-width,$0.maxX]}
        let ys=[top,area.minY]+edges.flatMap{[$0.minY-h,$0.maxY]}
        var result=NSRect(x:right,y:top,width:width,height:h)
        var best=(CGFloat.infinity,CGFloat.infinity,CGFloat.infinity,CGFloat.infinity)
        for x in xs where x>=area.minX && x<=right {
            for y in ys where y>=area.minY && y<=top {
                let frame=NSRect(x:x,y:y,width:width,height:h)
                func overlap(_ other:NSRect) -> CGFloat {
                    let r=frame.intersection(other)
                    return r.isNull ? 0 : r.width*r.height
                }
                // Prefer an unobscured card, then clear the main window.
                // Fill from the top down on the rightmost available edge.
                let score=(cards.reduce(CGFloat.zero){$0+overlap($1)},overlap(main),right-x,top-y)
                if score<best {best=score;result=frame}
            }
        }
        return result
    }

    // Keep the upper edge near the original card. A tall screenshot can
    // scroll at its enlarged width without squeezing the pixels to fit.
    static func enlarged(_ frame:NSRect,visible:NSRect,image:NSSize,caption:Bool) -> NSRect {
        let width=max(frame.width,min(960,floor(visible.width*0.60)))
        let imageHeight=(width-2*inset)*image.height/image.width
        let desired=ceil(header+inset+imageHeight+(caption ? 56 : 0))
        let height=max(frame.height,min(floor(visible.height*0.82),desired))
        let x=frame.midX<visible.midX ? frame.minX : frame.maxX-width
        return bounded(NSRect(x:x,y:frame.maxY-height,width:width,height:height),visible:visible)
    }

    static func bounded(_ frame:NSRect,visible:NSRect) -> NSRect {
        let area=visible.insetBy(dx:16,dy:16)
        let w=min(frame.width,area.width),h=min(frame.height,area.height)
        return NSRect(x:min(max(area.minX,frame.minX),area.maxX-w),
                      y:min(max(area.minY,frame.minY),area.maxY-h),width:w,height:h)
    }
}

private final class ResultPanel:NSPanel {
    override var canBecomeMain:Bool {false}
    override var canBecomeKey:Bool {false}
    private var saved:(small:NSRect,large:NSRect)?

    override func zoom(_ sender:Any?) {
        guard let host=contentView as? PinHostingView,let image=host.rootView.image,
              let visible=screen?.visibleFrame ?? NSScreen.main?.visibleFrame else {return}
        let target:NSRect
        if let saved {
            // A drag while enlarged should also move the restored card.
            let moved=saved.small.offsetBy(dx:frame.minX-saved.large.minX,dy:frame.minY-saved.large.minY)
            target=PinLayout.bounded(moved,visible:visible)
            self.saved=nil
        } else {
            target=PinLayout.enlarged(frame,visible:visible,image:image.size,caption:!host.rootView.text.isEmpty)
            saved=(frame,target)
        }
        host.rootView.expanded=saved != nil
        setFrame(target,display:true)
        orderFrontRegardless()
    }
}

private final class PinHostingView:NSHostingView<PinCard> {
    override func acceptsFirstMouse(for event:NSEvent?) -> Bool {true}
}

@MainActor final class ResultPins:NSObject,NSWindowDelegate {
    private var panels=[ResultPanel]()
    var count:Int {panels.count}

    func show(text:String,image:Data?=nil,title:String="SeekDive",avoiding:NSWindow?=nil) {
        guard NSApp != nil,let screen=avoiding?.screen ?? NSScreen.main ?? NSScreen.screens.first else {return}
        let hasText = !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        let picture=image.flatMap { data -> NSImage? in
            guard data.starts(with:[137,80,78,71,13,10,26,10]),let decoded=NSImage(data:data),
                  decoded.isValid,decoded.size.width>0,decoded.size.height>0 else {return nil}
            return decoded
        }
        guard hasText || picture != nil else {return}
        let main=avoiding.flatMap{$0.isVisible && !$0.isMiniaturized ? $0.frame : nil}
        let font=NSFont.systemFont(ofSize:15)
        let plain=text as NSString
        let preferred=picture == nil ? min(362,max(276,plain.size(withAttributes:[.font:font]).width+36)) : 388
        guard let layout=PinLayout(visible:screen.visibleFrame,avoiding:main,preferredWidth:preferred) else {return}
        let contentWidth=layout.width-2*PinLayout.inset
        let paragraph=NSMutableParagraphStyle()
        paragraph.lineSpacing=4
        let measured=plain.boundingRect(with:NSSize(width:contentWidth-8,height:layout.heightLimit),
                                         options:[.usesLineFragmentOrigin,.usesFontLeading],
                                         attributes:[.font:font,.paragraphStyle:paragraph])
        let textHeight=hasText ? max(22,ceil(measured.height)+4) : 0
        let padding=PinLayout.header+PinLayout.inset+(hasText && picture != nil ? 10 : 0)
        let imageHeight=picture.map {
            min(contentWidth*$0.size.height/$0.size.width,layout.heightLimit-padding-min(24,textHeight))
        } ?? 0
        if panels.count>=PinLayout.limit {panels.first?.close()}
        let frame=layout.frame(height:padding+textHeight+imageHeight,occupied:panels.map(\.frame))
        let panel=ResultPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.delegate=self
        panel.title=title
        panel.isFloatingPanel=true
        panel.level=NSWindow.Level(rawValue:NSWindow.Level.floating.rawValue+1)
        panel.collectionBehavior=[.canJoinAllApplications,.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        panel.hidesOnDeactivate=false
        panel.isReleasedWhenClosed=false
        panel.isRestorable=false
        panel.isExcludedFromWindowsMenu=true
        panel.isMovableByWindowBackground=true
        panel.isOpaque=false
        panel.backgroundColor = .clear
        panel.hasShadow=true
        let view=PinHostingView(rootView:PinCard(title:title,text:hasText ? text : "",image:picture,
                                                png:picture == nil ? nil : image,imageHeight:imageHeight,
                                                zoom:{[weak panel] in panel?.zoom(nil)},
                                                close:{[weak panel] in panel?.close()}))
        view.sizingOptions=[]
        panel.contentView=view
        panels.append(panel)
        panel.orderFrontRegardless()
    }

    func windowWillClose(_ notification:Notification) {
        guard let panel=notification.object as? ResultPanel else {return}
        panel.delegate=nil
        panel.contentView=nil
        panels.removeAll{$0 === panel}
    }
    func closeAll() {
        for panel in panels {panel.close()}
    }
}

private struct PinCard:View {
    let title:String
    let text:String
    let image:NSImage?
    let png:Data?
    let imageHeight:CGFloat
    let zoom:()->Void
    let close:()->Void
    var expanded=false
    @State private var hoveringImage=false
    private let accent=Color(red:0.25,green:0.32,blue:0.90)
    private let shape=RoundedRectangle(cornerRadius:17,style:.continuous)

    // Access the pasteboard only from a user's button click, with all data
    // already prepared so a conversion failure cannot erase previous content.
    private func copy(_ fill:(NSPasteboardItem)->Bool) -> Bool {
        let item=NSPasteboardItem()
        guard fill(item) else {return false}
        let board=NSPasteboard.general
        board.clearContents()
        return board.writeObjects([item])
    }
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:3) {
                HStack(spacing:8) {
                    Image(systemName:"pin.fill").font(.system(size:12,weight:.semibold))
                        .foregroundStyle(.white).frame(width:23,height:23)
                        .background(accent.gradient,in:RoundedRectangle(cornerRadius:7))
                    Text(verbatim:title).font(.system(size:13,weight:.semibold,design:.rounded))
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength:0)
                }.frame(maxHeight:.infinity).contentShape(Rectangle())
                    .gesture(WindowDragGesture()).help("拖动贴片")
                if !text.isEmpty {
                    PinAction(icon:"doc.on.doc",label:"复制文字") {
                        copy {$0.setString(text,forType:.string)}
                    }
                }
                if let image,let png {
                    PinAction(icon:"photo.on.rectangle",label:"复制图片") {
                        copy { item in
                            guard item.setData(png,forType:.png) else {return false}
                            if let tiff=image.tiffRepresentation {item.setData(tiff,forType:.tiff)}
                            return true
                        }
                    }
                }
                Button(action:close) {
                    Image(systemName:"xmark").font(.system(size:11,weight:.semibold))
                        .frame(width:26,height:26).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("关闭贴片").help("关闭贴片")
            }.padding(.leading,PinLayout.inset).padding(.trailing,10).frame(height:PinLayout.header)
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    if let image {
                        Button(action:zoom) {
                            Image(nsImage:image).resizable().interpolation(.high).scaledToFit()
                                .frame(maxWidth:.infinity,maxHeight:expanded ? nil : imageHeight)
                                .clipShape(RoundedRectangle(cornerRadius:9,style:.continuous))
                                .overlay(alignment:.bottomTrailing) {
                                    if hoveringImage {
                                        Image(systemName:expanded ? "minus.magnifyingglass":"plus.magnifyingglass")
                                            .foregroundStyle(.white).padding(7)
                                            .background(.black.opacity(0.64),in:Circle()).padding(7)
                                    }
                                }
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).onHover{hoveringImage=$0}
                            .accessibilityLabel(expanded ? "缩小结果图片":"放大结果图片")
                            .help(expanded ? "点击恢复贴片大小":"点击放大图片")
                    }
                    if !text.isEmpty {
                        Text(verbatim:text).font(.system(size:15)).lineSpacing(4)
                            .fixedSize(horizontal:false,vertical:true)
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }
                }.padding(.horizontal,PinLayout.inset).padding(.bottom,PinLayout.inset)
            }.id(expanded).scrollBounceBehavior(.basedOnSize)
        }.background(.regularMaterial,in:shape)
            .background(Color(nsColor:.windowBackgroundColor).opacity(0.88),in:shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12),lineWidth:1))
    }
}

private struct PinAction:View {
    let icon:String
    let label:String
    let perform:()->Bool
    @State private var copied:Bool?
    @State private var hovering=false
    var body:some View {
        Button {copied=perform()} label:{
            Image(systemName:copied.map{$0 ? "checkmark":"exclamationmark.triangle"} ?? icon)
                .font(.system(size:13,weight:.medium))
                .foregroundStyle(copied.map{$0 ? Color.green:Color.orange} ?? Color.secondary)
                .frame(width:26,height:26)
                .background(Color.primary.opacity(hovering ? 0.08:0),in:RoundedRectangle(cornerRadius:7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover{hovering=$0}
            .accessibilityLabel(label).help(copied.map{$0 ? "已复制":"复制失败"} ?? label)
            .task(id:copied) {
                guard copied != nil else {return}
                do {try await Task.sleep(for:.milliseconds(1300));copied=nil} catch {}
            }
    }
}
