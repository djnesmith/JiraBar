import AppKit
import os

/// The "Menu background" setting: how far the dropdown menus move from macOS's glass toward a
/// solid fill. 0 is the glass exactly as macOS draws it, 1 is fully solid.
enum MenuSolidity {
    /// Any stored value, made safe to draw with. A hand-edited or imported setting can hold
    /// anything a Double can, NaN included.
    static func clamped(_ value: Double) -> CGFloat {
        guard value.isFinite else { return 0 }
        return CGFloat(min(max(value, 0), 1))
    }

    /// The solid fill, one gray per appearance. Each sits at the legible end of the glass range the
    /// menu colors are measured against (`AppDelegateHelpersTests`, darkMenuRange / lightMenuRange):
    /// blending any glass value toward it stays inside that range, so every contrast those tests
    /// prove holds at every slider position.
    static let darkFill = NSColor(srgbRed: 0x2B / 255.0, green: 0x2B / 255.0, blue: 0x2B / 255.0, alpha: 1)
    static let lightFill = NSColor(srgbRed: 0xF1 / 255.0, green: 0xF1 / 255.0, blue: 0xF1 / 255.0, alpha: 1)

    static func fill(for appearance: NSAppearance) -> NSColor {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkFill : lightFill
    }
}

/// Lays a solid fill under the items of each of this app's open menus.
///
/// AppKit has no public way to change a menu's background. From macOS 26 a menu is two windows: an
/// `NSPopupMenuWindow` holding the items, and a separate glass window behind it whose content is a
/// public `NSGlassEffectView`. This adds one view at the bottom of the item window's content, so the
/// highlight, separators and colored text all still draw on top of it, and rounds it to the glass
/// view's own `cornerRadius`.
///
/// Anything unexpected — another window class, a content view without the menu's scroll view, no
/// matching glass window — leaves the menu alone and logs once. Only this process's windows are
/// ever seen (`NSWindow.didUpdateNotification` is in-process).
final class MenuBackdropInstaller {
    private let identifier: NSUserInterfaceItemIdentifier
    private let solidity: () -> Double
    private var observer: NSObjectProtocol?
    private var logged: Set<String> = []
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "JiraBar", category: "menu-background"
    )

    static let menuWindowClass = "NSPopupMenuWindow"
    static let menuScrollViewClass = "NSMenuScrollView"

    init(identifier: String = "jirabar.menuBackdrop", solidity: @escaping () -> Double) {
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        self.solidity = solidity
    }

    deinit { stop() }

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            self?.apply(to: window)
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// Runs on every update of every window of this app, so the common case (not a menu, or
    /// nothing to change) returns after a class-name compare and a property read.
    func apply(to window: NSWindow) {
        guard NSStringFromClass(type(of: window)) == Self.menuWindowClass else { return }
        guard #available(macOS 26.0, *) else { return }
        guard let content = window.contentView, Self.isMenuContent(content) else {
            logOnce("menu window content is not the expected shape; menu background left as glass")
            return
        }

        let amount = MenuSolidity.clamped(solidity())
        let existing = content.subviews.first { $0.identifier == identifier } as? MenuBackdropView
        guard amount > 0 else {
            existing?.removeFromSuperview()
            return
        }
        if let existing {
            if existing.alphaValue != amount { existing.alphaValue = amount }
            return
        }
        guard let radius = glassCornerRadius(matching: window) else {
            logOnce("no glass window found behind the menu; menu background left as glass")
            return
        }
        let backdrop = MenuBackdropView(frame: content.bounds, cornerRadius: radius)
        backdrop.identifier = identifier
        backdrop.alphaValue = amount
        content.addSubview(backdrop, positioned: .below, relativeTo: content.subviews.first)
    }

    /// A menu window's content holds the menu's scroll view directly; anything else is a layout this
    /// code was not written against.
    static func isMenuContent(_ view: NSView) -> Bool {
        view.subviews.contains { NSStringFromClass(type(of: $0)) == menuScrollViewClass }
    }

    /// The corner radius of the glass drawn behind `menuWindow`: the `NSGlassEffectView` whose
    /// on-screen rect is exactly the menu window's frame.
    ///
    /// `NSGlassEffectView` is only in the macOS 26 SDK (Xcode 26, Swift 6.2); CI builds with Xcode 16.4.
    /// Built with an older SDK there is no glass to match, so the menu is left alone.
    @available(macOS 26.0, *)
    private func glassCornerRadius(matching menuWindow: NSWindow) -> CGFloat? {
        #if compiler(>=6.2)
        for window in NSApp.windows where window !== menuWindow {
            guard let glass = window.contentView as? NSGlassEffectView else { continue }
            if window.convertToScreen(glass.convert(glass.bounds, to: nil)) == menuWindow.frame {
                return glass.cornerRadius
            }
        }
        #endif
        return nil
    }

    private func logOnce(_ message: String) {
        guard logged.insert(message).inserted else { return }
        Self.log.notice("\(message, privacy: .public)")
    }
}

/// The fill itself. Resolves its color from its own appearance, so light and dark each get their
/// gray and a switch while the app runs repaints it.
final class MenuBackdropView: NSView {
    init(frame: NSRect, cornerRadius: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = MenuSolidity.fill(for: effectiveAppearance).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Never takes a click or a hover: those belong to the menu items above it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
