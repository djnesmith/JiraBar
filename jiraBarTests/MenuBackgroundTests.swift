import XCTest
import AppKit
import Defaults
@testable import jiraBar

final class MenuSolidityTests: XCTestCase {

    func testClampKeepsTheSettingInRange() {
        XCTAssertEqual(MenuSolidity.clamped(0), 0)
        XCTAssertEqual(MenuSolidity.clamped(0.35), 0.35, accuracy: 1e-9)
        XCTAssertEqual(MenuSolidity.clamped(1), 1)
        XCTAssertEqual(MenuSolidity.clamped(-0.5), 0)
        XCTAssertEqual(MenuSolidity.clamped(4), 1)
        XCTAssertEqual(MenuSolidity.clamped(.nan), 0)
        XCTAssertEqual(MenuSolidity.clamped(.infinity), 0)
    }

    func testFillFollowsTheAppearance() {
        XCTAssertEqual(MenuSolidity.fill(for: NSAppearance(named: .darkAqua)!), MenuSolidity.darkFill)
        XCTAssertEqual(MenuSolidity.fill(for: NSAppearance(named: .vibrantDark)!), MenuSolidity.darkFill)
        XCTAssertEqual(MenuSolidity.fill(for: NSAppearance(named: .aqua)!), MenuSolidity.lightFill)
    }

    /// The menu colors are proven legible against the whole glass range. A fill inside that range
    /// keeps every blend of glass and fill inside it too, so those proofs cover every slider value.
    func testEachFillSitsInsideItsGlassRange() {
        assertInside(MenuSolidity.darkFill, darkMenuRange, "dark")
        assertInside(MenuSolidity.lightFill, lightMenuRange, "light")
    }

    /// Export All / Import All carries the setting, and an imported file cannot store a value the
    /// slider could not have set.
    func testSettingSurvivesABackupRoundTripAndImportsClamped() throws {
        let saved = Defaults[.menuSolidity]
        defer { Defaults[.menuSolidity] = saved }

        Defaults[.menuSolidity] = 0.45
        let backup = AppSettings.snapshot()
        Defaults[.menuSolidity] = 0
        backup.apply()
        XCTAssertEqual(Defaults[.menuSolidity], 0.45, accuracy: 1e-9)

        let file = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"version":1,"menuSolidity":7}"#.utf8))
        file.apply()
        XCTAssertEqual(Defaults[.menuSolidity], 1)
    }

    private func assertInside(_ color: NSColor, _ range: [[CGFloat]], _ name: String) {
        guard let c = color.usingColorSpace(.sRGB), range.count == 2 else { return XCTFail(name) }
        let fill = [c.redComponent, c.greenComponent, c.blueComponent]
        for i in 0..<3 {
            let lo = min(range[0][i], range[1][i]), hi = max(range[0][i], range[1][i])
            XCTAssertTrue((lo - 1e-6)...(hi + 1e-6) ~= fill[i], "\(name) fill channel \(i) = \(fill[i]) is outside \(lo)...\(hi)")
        }
    }
}

/// Opens a real menu in the test host and checks what the installer did to its window. The menu
/// shows on screen for a fraction of a second and is closed by `cancelTracking`, no click involved.
final class MenuBackdropInstallerTests: XCTestCase {

    private struct Seen {
        var menuWindows = 0
        var expectedShape = false
        var backdrops = 0
        var backdropIsBottom = false
        var alpha: CGFloat = -1
        var radius: CGFloat = -1
        var glassRadius: CGFloat = -2
        var fillsContent = false
        var backdropsAfterRepeat = -1
        var backdropsAtZero = -1
    }

    func testBackdropLandsUnderTheItemsAndLeavesAtZero() throws {
        #if !compiler(>=6.2)
        throw XCTSkip("NSGlassEffectView needs the macOS 26 SDK (Xcode 26)")
        #else
        guard #available(macOS 26.0, *) else { throw XCTSkip("menus are glass only from macOS 26") }
        let id = "test.menuBackdrop"
        var solidity = 0.6
        let installer = MenuBackdropInstaller(identifier: id, solidity: { solidity })

        let menu = NSMenu()
        menu.addItem(withTitle: "Row", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Another row", action: nil, keyEquivalent: "")

        var seen = Seen()
        let timer = Timer(timeInterval: 0.4, repeats: false) { _ in
            defer { menu.cancelTracking() }
            for window in NSApp.windows where NSStringFromClass(type(of: window)) == MenuBackdropInstaller.menuWindowClass {
                seen.menuWindows += 1
                guard let content = window.contentView else { continue }
                seen.expectedShape = MenuBackdropInstaller.isMenuContent(content)
                installer.apply(to: window)
                let backdrops = content.subviews.filter { $0.identifier?.rawValue == id }
                seen.backdrops = backdrops.count
                seen.backdropIsBottom = content.subviews.first?.identifier?.rawValue == id
                if let b = backdrops.first {
                    seen.alpha = b.alphaValue
                    seen.radius = b.layer?.cornerRadius ?? -1
                    seen.fillsContent = b.frame == content.bounds
                }
                for w in NSApp.windows {
                    if let g = w.contentView as? NSGlassEffectView,
                       w.convertToScreen(g.convert(g.bounds, to: nil)) == window.frame {
                        seen.glassRadius = g.cornerRadius
                    }
                }
                installer.apply(to: window)
                seen.backdropsAfterRepeat = content.subviews.filter { $0.identifier?.rawValue == id }.count
                solidity = 0
                installer.apply(to: window)
                seen.backdropsAtZero = content.subviews.filter { $0.identifier?.rawValue == id }.count
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        menu.popUp(positioning: nil, at: NSPoint(x: 200, y: 200), in: nil)

        XCTAssertEqual(seen.menuWindows, 1)
        XCTAssertTrue(seen.expectedShape)
        XCTAssertEqual(seen.backdrops, 1)
        XCTAssertTrue(seen.backdropIsBottom, "the fill must sit under the items, highlight and separators")
        XCTAssertEqual(seen.alpha, 0.6, accuracy: 1e-6)
        XCTAssertEqual(seen.radius, seen.glassRadius)
        XCTAssertGreaterThan(seen.radius, 0)
        XCTAssertTrue(seen.fillsContent)
        XCTAssertEqual(seen.backdropsAfterRepeat, 1, "a second update must not stack a second fill")
        XCTAssertEqual(seen.backdropsAtZero, 0, "0 must be today's glass, untouched")
        #endif
    }

    func testLeavesOtherWindowsAndShapesAlone() {
        let installer = MenuBackdropInstaller(identifier: "test.menuBackdrop", solidity: { 1 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let before = window.contentView?.subviews.count
        installer.apply(to: window)
        XCTAssertEqual(window.contentView?.subviews.count, before)
        XCTAssertFalse(MenuBackdropInstaller.isMenuContent(NSView()))
    }
}
