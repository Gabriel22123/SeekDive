import AppKit
import SwiftUI
import QuartzCore

// The content may be any SwiftUI view. These public NSHostingView settings
// allow the pill to use the area normally reserved for the traffic lights.
@MainActor private protocol HostingLayout: AnyObject {
    var sizingOptions: NSHostingSizingOptions { get set }
    var safeAreaRegions: SafeAreaRegions { get set }
}
extension NSHostingView: HostingLayout {}

// Attach only to Workspace. Never activate the app, order windows, or change
// the key window while a different application is receiving desktop actions.
struct MainWindowLevel: NSViewRepresentable {
    enum Presentation:Equatable {
        case expanded
        case moving(NSSize,CGFloat)
        case compact
    }
    let pinned: Bool
    var compact = false
    var present: ((Presentation) -> Void)?
    static let compactSize = NSSize(width: 368, height: 58)

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.isHidden = true
        view.configure(pinned: pinned, compact: compact, present:present)
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.configure(pinned: pinned, compact: compact, present:present)
    }

    // Each group of mutually exclusive AppKit flags must have a single role.
    static func floatingBehavior(_ original: NSWindow.CollectionBehavior) -> NSWindow.CollectionBehavior {
        original.subtracting([.primary, .auxiliary, .moveToActiveSpace, .fullScreenPrimary, .fullScreenNone])
            .union([.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary])
    }

    // Always use the current top midpoint, including after a drag to a different
    // display. The original size is independent of the original screen location.
    static func resizedFrame(_ frame: NSRect, to size: NSSize, in visible: NSRect) -> NSRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        return NSRect(x: min(max(frame.midX - width / 2, visible.minX), visible.maxX - width),
                      y: min(max(frame.maxY - height, visible.minY), visible.maxY - height),
                      width: width, height: height)
    }

    // Retain the titled SwiftUI window and its content hierarchy. Changing to
    // a borderless NSWindow can recreate the title bar and detach the workspace.
    @MainActor private struct ExpandedWindow {
        let size, minimum, maximum: NSSize
        let opaque, shadow, drag, transparentTitle, resizable: Bool
        let background: NSColor
        let title: NSWindow.TitleVisibility
        let separator: NSTitlebarSeparatorStyle
        let buttons: [(NSWindow.ButtonType, Bool)]
        let sizing: NSHostingSizingOptions
        let safeArea: SafeAreaRegions
        let topInset:CGFloat

        init(_ w: NSWindow, host: HostingLayout?) {
            size = w.frame.size
            topInset = max(0,w.frame.height-w.contentLayoutRect.maxY)
            minimum = w.minSize
            maximum = w.maxSize
            resizable = w.styleMask.contains(.resizable)
            sizing = host?.sizingOptions ?? []
            safeArea = host?.safeAreaRegions ?? .all
            opaque = w.isOpaque
            shadow = w.hasShadow
            drag = w.isMovableByWindowBackground
            background = w.backgroundColor
            transparentTitle = w.titlebarAppearsTransparent
            title = w.titleVisibility
            separator = w.titlebarSeparatorStyle
            buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { kind in
                w.standardWindowButton(kind).map { (kind, $0.isHidden) }
            }
        }

        func setAppearance(on w: NSWindow, compact: Bool) {
            if resizable {
                if compact { w.styleMask.remove(.resizable) }
                else { w.styleMask.insert(.resizable) }
            }
            w.titleVisibility = compact ? .hidden : title
            w.titlebarAppearsTransparent = compact || transparentTitle
            w.titlebarSeparatorStyle = compact ? .none : separator
            for (kind, hidden) in buttons { w.standardWindowButton(kind)?.isHidden = compact || hidden }
            w.isMovableByWindowBackground = compact || drag
            w.isOpaque = compact ? false : opaque
            w.backgroundColor = compact ? .clear : background
            w.hasShadow = compact ? false : shadow
        }
    }

    final class Anchor: NSView {
        private var pinned = false
        private var compact = false
        private var resizePending = false
        private var exitingFullScreen = false
        private var expanded: ExpandedWindow?
        private var original: (NSWindow.Level, NSWindow.CollectionBehavior, Bool)?
        private var present: ((Presentation)->Void)?
        private var destinationCompact=false
        private var animation: Motion?
        private var link: CADisplayLink?

        func configure(pinned: Bool, compact: Bool, present:((Presentation)->Void)?) {
            self.pinned = pinned
            self.compact = compact
            self.present = present
            apply()
        }

        override func viewWillMove(toWindow next: NSWindow?) {
            if let window, window !== next {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: window)
                exitingFullScreen = false
                stopAnimation()
                if expanded != nil { resize(window, compact: false, animate: false, notify:false) }
                restoreLevel(window)
            }
            super.viewWillMove(toWindow: next)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        @objc private func didExitFullScreen(_ notification: Notification) {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: notification.object)
            exitingFullScreen = false
            apply()
        }

        private func apply() {
            guard let window, !window.isSheet, !(window is NSPanel) else { return }
            // A full-screen window cannot shrink until its transition completes.
            if window.styleMask.contains(.fullScreen) {
                guard compact, !exitingFullScreen else {return}
                exitingFullScreen = true
                NotificationCenter.default.addObserver(self, selector: #selector(didExitFullScreen(_:)),
                    name: NSWindow.didExitFullScreenNotification, object: window)
                DispatchQueue.main.async { [weak window] in
                    if let window,window.styleMask.contains(.fullScreen) {window.toggleFullScreen(nil)}
                }
                return
            }
            if pinned { pin(window) } else { restoreLevel(window) }
            guard compact != destinationCompact, !resizePending else { return }
            // Leave the current SwiftUI layout transaction before asking AppKit
            // to resize. A second toggle in the same transaction supersedes this one.
            resizePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.resizePending = false
                guard let window = self.window, !window.isSheet, !(window is NSPanel),
                      !window.styleMask.contains(.fullScreen),
                      self.compact != self.destinationCompact else { return }
                let animate = self.present != nil && window.isVisible && !window.isMiniaturized &&
                    window.attachedSheet == nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.resize(window, compact: self.compact, animate: animate)
            }
        }

        private var hostingView: HostingLayout? {
            var parent = superview
            while let view = parent {
                if let host = view as? HostingLayout { return host }
                parent = view.superview
            }
            return nil
        }

        private struct Motion {
            let start:CFTimeInterval
            let duration:CFTimeInterval
            let from,to,returnFrame:NSRect

            func frame(at time:CFTimeInterval,scale:CGFloat)->NSRect {
                let t=min(1,max(0,(time-start)/duration))
                // Gentle acceleration and a longer deceleration, no overshoot.
                let p=t*t*(6+t*(-8+3*t))
                func value(_ a:CGFloat,_ b:CGFloat)->CGFloat {
                    ((a+(b-a)*p)*scale).rounded()/scale
                }
                let w=value(from.width,to.width),h=value(from.height,to.height)
                return NSRect(x:value(from.midX,to.midX)-w/2,y:value(from.maxY,to.maxY)-h,width:w,height:h)
            }
        }
        private func stopAnimation() {
            link?.invalidate()
            link=nil
            animation=nil
        }

        @objc private func advance(_ sender:CADisplayLink) {
            guard sender===link,let motion=animation,let window else {return}
            let time=CACurrentMediaTime()
            if time>=motion.start+motion.duration || !window.isVisible || window.attachedSheet != nil {
                finish(window,to:motion.to)
                return
            }
            let next=motion.frame(at:time,scale:window.backingScaleFactor)
            if next != window.frame {window.setFrame(next,display:false)}
        }

        private func resize(_ window: NSWindow, compact: Bool, animate: Bool, notify:Bool=true) {
            let previous=animation
            stopAnimation()
            let host = window.contentView as? HostingLayout ?? hostingView
            let normal = expanded ?? ExpandedWindow(window, host: host)
            expanded = normal
            destinationCompact=compact
            let from = window.frame
            let anchor = NSPoint(x: from.midX, y: from.maxY - 1)
            let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? window.screen ?? NSScreen.main
            let size = compact ? MainWindowLevel.compactSize : normal.size
            // AppKit rounds intermediate frames. On reversal reuse the exact
            // endpoint, so repeated toggles do not slowly move the top anchor.
            let bounds=screen?.visibleFrame ?? .infinite
            let target:NSRect
            if let previous,bounds.contains(previous.returnFrame) {
                target=previous.returnFrame
            } else {
                target=MainWindowLevel.resizedFrame(from,to:size,in:bounds)
            }
            host?.sizingOptions = []
            host?.safeAreaRegions = []
            if animate {present?(.moving(normal.size,normal.topInset))}
            window.minSize = .zero
            window.maxSize = normal.maximum
            guard animate,from != target else {
                finish(window,to:target,notify:notify)
                return
            }
            // Keep the same window and let its real frame drive the SwiftUI
            // transition. Reversals start from the last displayed size.
            normal.setAppearance(on:window,compact:true)
            let distance=min(1,abs(from.height-target.height)/max(1,normal.size.height-MainWindowLevel.compactSize.height))
            let duration=(compact ? 0.28 : 0.30)*max(0.38,sqrt(distance))
            animation=Motion(start:CACurrentMediaTime(),duration:duration,from:from,to:target,returnFrame:previous?.to ?? from)
            let driver=window.displayLink(target:self,selector:#selector(advance(_:)))
            link=driver
            driver.add(to:.main,forMode:.common)
            // Window display links can pause when a Space becomes occluded.
            DispatchQueue.main.asyncAfter(deadline:.now()+duration+0.08) { [weak self,weak driver] in
                guard let self,let driver,self.link===driver,let window=self.window else {return}
                self.finish(window,to:target)
            }
        }

        private func finish(_ window:NSWindow,to target:NSRect,notify:Bool=true) {
            stopAnimation()
            guard let normal=expanded else {return}
            let compact=destinationCompact
            let host = window.contentView as? HostingLayout ?? hostingView
            if notify {present?(compact ? .compact : .expanded)}
            host?.safeAreaRegions = compact ? [] : normal.safeArea
            normal.setAppearance(on:window,compact:compact)
            window.setFrame(target,display:window.isVisible)
            window.contentView?.layoutSubtreeIfNeeded()
            window.minSize = compact ? target.size : normal.minimum
            window.maxSize = compact ? target.size : normal.maximum
            if !compact { host?.sizingOptions = normal.sizing; expanded=nil }
            window.invalidateShadow()
        }

        private func pin(_ window: NSWindow) {
            if original == nil {
                original = (window.level, window.collectionBehavior, window.hidesOnDeactivate)
            }
            let behavior = MainWindowLevel.floatingBehavior(window.collectionBehavior)
            if window.collectionBehavior != behavior { window.collectionBehavior = behavior }
            if window.hidesOnDeactivate { window.hidesOnDeactivate = false }
            if window.level != .floating { window.level = .floating }
        }

        private func restoreLevel(_ window: NSWindow) {
            guard let (level, behavior, hides) = original else { return }
            original = nil
            window.level = level
            window.collectionBehavior = behavior
            window.hidesOnDeactivate = hides
        }
    }
}
