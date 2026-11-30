import AppKit
import QuartzCore
import SwiftUI

/// THE PILL: one window at the bottom of the display, with one view (`PillView`), for a dictation
/// and for a capture alike. A capture is a version of the dictation's pill: the same capsule, with
/// its own row. A dictation that becomes a capture (README, "Dictation becomes a capture") changes
/// the row in place, in the same pass as the ⇧ that asks for it; it is never two windows.
///
/// One owner draws in it at a time. A capture's pill is in no screen picture, no movie and no share
/// of the screen. The pill can be dragged anywhere, and it stays there for every later pill, on any
/// display; a double click puts it back at the bottom middle. A click on it never makes this app
/// active: the app in front keeps the keyboard. A newer owner covers the one before, which comes back when the newer one
/// hides (a dictation during a capture started by ⌥⇧S).
@MainActor
final class Pill: ObservableObject {
    static let shared = Pill()

    enum Owner: String {
        case dictation, capture
    }

    static let height: CGFloat = 38
    /// A dictation's width: a capture's is at least this, so that a dictation that becomes a capture keeps its size.
    static let dictationWidth: CGFloat = 460
    /// A capsule, as a rounded rectangle of half the height: a `Capsule` drew a hairline beside its ends.
    static let shape = RoundedRectangle(cornerRadius: height / 2, style: .circular)
    /// From the bottom of the display's visible frame (above the Dock).
    static let bottom: CGFloat = 90

    /// What each owner's row shows.
    let dictation = DictationPillModel()
    let capture = CapturePill()
    /// The owner whose row the view draws.
    @Published private(set) var drawn: Owner
    /// A click on the pill (a press let go where it was, not a drag) does this while that owner
    /// draws: a dictation sent to iterate opens its agent's chat.
    var clicked: (owner: Owner, act: () -> Void)?

    /// A pill of its own, for a drawing (`--render-input`, `--render-capture`).
    init(drawing owner: Owner = .dictation) {
        drawn = owner
    }

    private struct Shown {
        let owner: Owner
        var width: CGFloat
        var screen: NSScreen?
        /// It comes back when a newer owner hides; not after `handOver`.
        var comesBack = true
    }

    private var panel: NSPanel?
    private var shown: Shown?
    /// The owner a newer one covers.
    private var covered: Shown?

    /// Whether `owner` draws in the pill and it is on the screen.
    func isShown(_ owner: Owner) -> Bool { shown?.owner == owner && panel?.isVisible == true }

    /// Whether the pill shows in pictures, movies and shares of the screen now.
    var isShared: Bool { panel.map { $0.sharingType != .none } ?? true }

    /// `owner` draws its row in the pill, `width` points wide, at the bottom of `screen` (the
    /// display under the pointer when nil).
    func show(_ owner: Owner, width: CGFloat, on screen: NSScreen? = nil) {
        if let shown, shown.owner != owner, shown.comesBack, panel?.isVisible == true, covered?.owner != owner { covered = shown }
        if shown?.owner != owner || panel?.isVisible != true {
            shown = Shown(owner: owner, width: width, screen: screen ?? Self.screenUnderPointer)
        } else {
            shown?.width = width
        }
        put()
    }

    /// `owner` stays in sight until the next owner draws, which takes the pill for good: a dictation
    /// that becomes a capture. It goes by itself after `seconds` if nobody draws.
    func handOver(_ owner: Owner, orHideAfter seconds: Double) {
        if covered?.owner == owner { covered = nil }
        guard shown?.owner == owner else { return }
        shown?.comesBack = false
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.hide(owner) }
    }

    /// `owner` is done: the pill goes, or shows the owner it covered.
    func hide(_ owner: Owner) {
        if covered?.owner == owner { covered = nil }
        guard shown?.owner == owner else { return }
        if let covered {
            self.covered = nil
            shown = covered
            return put()
        }
        shown = nil
        panel?.orderOut(nil)
    }

    private func put() {
        guard let shown else { return }
        let panel = self.panel ?? makePanel()
        // a capture's pill is in no picture or movie of the screen: its ink is
        panel.sharingType = shown.owner == .capture ? .none : .readOnly
        let visible = (shown.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        panel.setFrame(Self.frame(width: shown.width, in: visible, moved: Self.moved), display: false)
        if drawn != shown.owner {
            drawn = shown.owner
            // the new row is on the screen now, before the work that follows in this pass (a
            // capture's start, the end of the listening)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            CATransaction.flush()
        }
        OffScreen.orderFront(panel) { panel.orderFrontRegardless() }
    }

    /// The pill's frame in a display's visible frame: at the bottom middle, moved by the person's
    /// drag, and always whole on the display.
    static func frame(width: CGFloat, in visible: NSRect, moved: CGSize) -> NSRect {
        let x = visible.midX - width / 2 + moved.width
        let y = visible.minY + bottom + moved.height
        return NSRect(
            x: min(max(x, visible.minX), visible.maxX - width),
            y: min(max(y, visible.minY), visible.maxY - height),
            width: width, height: height)
    }

    /// How far the person dragged the pill from the bottom middle, its centre's move in points.
    private static var moved: CGSize {
        get {
            let pair = AppEnvironment.current.defaults.array(forKey: "pill.moved") as? [Double] ?? []
            return pair.count == 2 ? CGSize(width: pair[0], height: pair[1]) : .zero
        }
        set { AppEnvironment.current.defaults.set([Double(newValue.width), Double(newValue.height)], forKey: "pill.moved") }
    }

    /// The person let go of the pill: where it is now is where every later pill goes.
    fileprivate func dragged() {
        guard let panel, let visible = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        Self.moved = CGSize(width: panel.frame.midX - visible.midX, height: panel.frame.minY - (visible.minY + Self.bottom))
        // a pill dragged to another display stays on it
        if let screen = panel.screen { shown?.screen = screen }
    }

    /// A double click: the pill goes back to the bottom middle.
    fileprivate func putBack() {
        Self.moved = .zero
        put()
    }

    private static var screenUnderPointer: NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
    }

    /// The window, made once, with the one view in it.
    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // over the capture's ink
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PillView(pill: self, canDrag: true))
        // the window's size is the pill's: a new word lays out the row, never the window
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        self.panel = panel
        return panel
    }
}

/// The one view of the pill: the capsule, and the row of the owner that draws in it.
struct PillView: View {
    @ObservedObject var pill: Pill
    /// A drawing's clock: the time at that moment, with no timer.
    var now: Date?
    /// The pill on the screen: it can be dragged. A drawing has no window to drag.
    var canDrag = false

    var body: some View {
        Group {
            switch pill.drawn {
            case .dictation: DictationPillRow(model: pill.dictation)
            case .capture: CapturePillRow(pill: pill.capture, now: now)
            }
        }
        .font(.system(size: Theme.Size.pillText))
        .foregroundStyle(Theme.t1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // under the row: its buttons take their clicks, the rest of the pill drags
        .background { if canDrag { PillDragArea(pill: pill) } }
        .background(Theme.surface, in: Pill.shape)
        .overlay(Pill.shape.strokeBorder(Theme.edge, lineWidth: 1))
    }
}

/// The part of the pill that drags its window: everything but the buttons. A double click puts the
/// pill back at the bottom middle.
private struct PillDragArea: NSViewRepresentable {
    let pill: Pill

    func makeNSView(context: Context) -> Area { Area(pill: pill) }
    func updateNSView(_ view: Area, context: Context) {}

    final class Area: NSView {
        private let pill: Pill

        init(pill: Pill) {
            self.pill = pill
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        // the first click drags, with no click to make the window key first
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard event.clickCount < 2 else { return pill.putBack() }
            // AppKit moves the window until the button is let go, then returns
            let before = window?.frame.origin
            window?.performDrag(with: event)
            // let go where it was pressed: a click
            if window?.frame.origin == before, let clicked = pill.clicked, clicked.owner == pill.drawn { return clicked.act() }
            pill.dragged()
        }
    }
}
