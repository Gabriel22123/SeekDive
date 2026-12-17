import AppKit
import CoreImage
import ScreenCaptureKit

// Vision boxes use a bottom-left origin. Keep the full OCR result locally,
// independent of the shortened label rendered in the model's tool list.
struct ScreenTarget {
    let label:String
    let box:CGRect

    init?(_ label:String,_ box:CGRect) {
        guard !label.isEmpty,box.width>0,box.height>0,
              CGRect(x:0,y:0,width:1,height:1).contains(box) else {return nil}
        self.label=label
        self.box=box
    }

    func point(in frame:CGRect) -> CGPoint {
        CGPoint(x:frame.minX+box.midX*frame.width,y:frame.minY+(1-box.midY)*frame.height)
    }

    var location:String {
        let center=point(in:CGRect(x:0,y:0,width:1000,height:1000))
        return "(\(Int(center.x.rounded())),\(Int(center.y.rounded())))"
    }
    // AX and Quartz have a top-left origin. Pixel comparison uses the same
    // normalized bottom-left coordinates as the local Vision observations.
    static func visualRegion(_ box:CGRect,window:CGRect)->ScreenTarget? {
        guard window.width>0,window.height>0,!window.isInfinite,!box.isEmpty,window.contains(box),
              box.width<=420,box.height<=120 else {return nil}
        return ScreenTarget("region",CGRect(x:(box.minX-window.minX)/window.width,
            y:(window.maxY-box.maxY)/window.height,width:box.width/window.width,height:box.height/window.height))
    }

    func matches(_ words:[(String,CGRect)]) -> Bool {
        let center=CGPoint(x:box.midX,y:box.midY)
        let hits=words.filter{$0.1.contains(center)}
        guard hits.count==1,let (text,fresh)=hits.first,text==label,
              abs(box.midX-fresh.midX)<=0.004,abs(box.midY-fresh.midY)<=0.004 else {return false}
        let overlap=box.intersection(fresh)
        return overlap.width*overlap.height>=0.75*max(box.width*box.height,fresh.width*fresh.height)
    }

    // Hover and focus effects can change pixels underneath the same word.
    // Wait at least one feed interval after such a change and recognize the
    // settled frame. The caller checks the actual window and hit on every
    // sample. Never reuse an OCR result across a local visual transition.
    @MainActor func confirmed(from original:CGImage,current:() throws -> CGImage?,
                              recognize:(CGImage) async throws -> [(String,CGRect)]) async throws -> CGImage {
        var reference=original
        for _ in 0..<5 {
            try Task.checkCancellation()
            guard let image=try current(),image.width==original.width,image.height==original.height
            else {throw Issue("画面已中断或尺寸变化，请重新识屏。")}
            if !unchanged(reference,image) {
                reference=image
                try await Task.sleep(for:.milliseconds(110))
                continue
            }
            let results=try await recognize(image)
            try Task.checkCancellation()
            guard matches(results) else {throw Issue("文字、位置有变化或命中多个目标，请重新识屏。")}
            if unchanged(image,try current()) {return image}
            reference=image
        }
        throw Issue("目标仍在变化，请等界面稳定后重新识屏。")
    }

    // The stream may advance during OCR. Compare only the text and its
    // immediate border, never unrelated notifications or blinking cursors.
    func unchanged(_ before:CGImage,_ latest:CGImage?) -> Bool {
        guard let latest,latest.width==before.width,latest.height==before.height else {return false}
        if before === latest {return true}
        let width=CGFloat(before.width),height=CGFloat(before.height)
        let region=CGRect(x:box.minX*width,y:(1-box.maxY)*height,width:box.width*width,height:box.height*height)
            .insetBy(dx:-2,dy:-2).integral.intersection(CGRect(x:0,y:0,width:width,height:height))
        let w=Int(region.width),h=Int(region.height)
        func pixels(_ frame:CGImage) -> CGContext? {
            guard let crop=frame.cropping(to:region),
                  let bitmap=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                       space:CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return nil}
            bitmap.setBlendMode(.copy)
            bitmap.draw(crop,in:CGRect(x:0,y:0,width:w,height:h))
            return bitmap
        }
        guard let a=pixels(before),let b=pixels(latest) else {return false}
        return withExtendedLifetime((a,b)) {
            guard let left=a.data,let right=b.data else {return false}
            return memcmp(left,right,w*h*4)==0
        }
    }
}

// Copy frames off the WindowServer surface pool before publishing. Only a
// complete frame may replace the last one. Static windows may emit idle frames.
private final class FrameSink: NSObject, SCStreamOutput, SCStreamDelegate {
    let frames: AsyncStream<CGImage>.Continuation
    private let context = CIContext(options:[.cacheIntermediates:false])
    // Called on a serial queue. Ignore row padding, which can vary in otherwise identical frames.
    private var previous = [UInt8]()
    private func newPixels(_ buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer,.readOnly)==kCVReturnSuccess else {return true}
        defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
        guard let base=CVPixelBufferGetBaseAddress(buffer) else {return true}
        let row=CVPixelBufferGetWidth(buffer)*4, stride=CVPixelBufferGetBytesPerRow(buffer)
        let height=CVPixelBufferGetHeight(buffer)
        guard stride>=row, row>0, height>0 else {return true}
        var different=previous.count != row*height
        if different { previous = [UInt8](repeating:0,count:row*height) }
        previous.withUnsafeMutableBytes { out in
            for y in 0..<height {
                let dest=out.baseAddress!.advanced(by:y*row), source=base.advanced(by:y*stride)
                if memcmp(dest,source,row) != 0 {
                    different=true
                    memcpy(dest,source,row)
                }
            }
        }
        return different
    }
    init(_ output:AsyncStream<CGImage>.Continuation) { frames=output }
    func stream(_ stream:SCStream, didStopWithError error:Error) { frames.finish() }
    func stream(_ stream:SCStream,didOutputSampleBuffer sample:CMSampleBuffer,of type:SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let a=CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]],
              let code=a.first?[.status] as? Int,let status=SCFrameStatus(rawValue:code) else { return }
        if status == .stopped || status == .blank || status == .suspended { frames.finish();return }
        guard status == .complete, let buffer=sample.imageBuffer, newPixels(buffer) else {return}
        let frame=CIImage(cvPixelBuffer:buffer)
        if let image=context.createCGImage(frame,from:frame.extent,format:.BGRA8,
                    colorSpace:CGColorSpace(name:CGColorSpace.sRGB)!,deferred:false) {
            frames.yield(image)
        }
    }
}

@MainActor final class WindowFeed:ObservableObject {
    @Published private(set) var image:CGImage?
    @Published private(set) var revision:UInt64=0
    @Published private(set) var message="准备实时预览…"
    private var session=UUID()
    private var stream:SCStream?
    private var sink:FrameSink?
    private var reader:Task<Void,Never>?
    private var windowID:CGWindowID?
    var changed: (() -> Void)?
    static func configuration(_ window:SCWindow) -> SCStreamConfiguration {
        let cfg=SCStreamConfiguration(), frame=window.frame
        let scale=min(2,1500/max(frame.width,frame.height))
        cfg.width=Int(frame.width*scale); cfg.height=Int(frame.height*scale)
        cfg.showsCursor=false; cfg.ignoreShadowsSingleWindow=true
        cfg.minimumFrameInterval=CMTime(value:1,timescale:12)
        cfg.queueDepth=3; cfg.capturesAudio=false
        cfg.pixelFormat=kCVPixelFormatType_32BGRA
        cfg.colorSpaceName=CGColorSpace.sRGB
        return cfg
    }
    func start(_ window:SCWindow) {
        stop()
        let id=session
        windowID=window.windowID; message="正在连接窗口…"
        let (frames,continuation)=AsyncStream<CGImage>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let sink=FrameSink(continuation)
        let filter=SCContentFilter(desktopIndependentWindow:window)
        let stream=SCStream(filter:filter,configuration:Self.configuration(window),delegate:sink)
        self.stream=stream; self.sink=sink
        reader=Task { [weak self] in
            do {
                try stream.addStreamOutput(sink,type:.screen,sampleHandlerQueue:DispatchQueue(label:"SeekDive.frames",qos:.userInitiated))
                try await stream.startCapture()
                guard self?.session==id else { try? await stream.stopCapture(); return }
                for await frame in frames {
                    guard let self, self.session==id else {return}
                    self.image=frame; self.revision &+= 1
                    self.message="本地实时预览"
                    self.changed?()
                }
                if self?.session==id {self?.stop("画面中断，请重新选择窗口。"); self?.changed?()}
            } catch {
                if self?.session==id { self?.stop(error.localizedDescription); self?.changed?() }
            }
        }
    }
    func stop(_ reason:String="已关闭实时预览") {
        session=UUID()
        reader?.cancel(); reader=nil
        sink?.frames.finish(); sink=nil
        if let stream {Task { try? await stream.stopCapture() }}
        stream=nil; image=nil; windowID=nil; revision &+= 1; message=reason
    }
    func snapshot(_ window:SCWindow) throws -> Observation {
        guard window.windowID==windowID, let image else {throw Issue(message)}
        return try Self.snapshot(image)
    }
    static func snapshot(_ image:CGImage) throws -> Observation {
        guard let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])
        else {throw Issue("无法编码关键帧。")}
        return Observation(png:png,demo:false)
    }
    func check(_ version:UInt64) throws {
        guard image != nil, revision==version else {throw Issue("窗口画面已更新，本次点击已作废。")}
    }
}
