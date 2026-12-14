import AppKit
import XCTest
@testable import BrowserChooser

final class SetupWindowTests: XCTestCase {
    @MainActor
    func testSetupWindowOffersOneButtonUntilWebLinksAreHandled() throws {
        var handles = false
        var applyCount = 0
        let setup = WebLinkSetup(
            handlesWebLinks: { handles },
            useForWebLinks: { done in
                applyCount += 1
                handles = true
                done(nil)
            }
        )
        let controller = makeController(setup: setup)
        let views = allSubviews(of: try XCTUnwrap(controller.window?.contentView))
        let heading = try XCTUnwrap(label(views, "setup-heading"))
        let detail = try XCTUnwrap(label(views, "setup-detail"))
        let button = try XCTUnwrap(button(views, "setup-use-web-links"))

        XCTAssertEqual(heading.stringValue, "Links still open in your old browser")
        XCTAssertEqual(detail.stringValue, "One click. After that, every link asks which browser.")
        XCTAssertFalse(button.isHidden)

        button.performClick(nil)
        XCTAssertEqual(applyCount, 1)
        XCTAssertEqual(heading.stringValue, "You're set")
        XCTAssertEqual(detail.stringValue, "Click any link. Press a number to pick the browser.")
        XCTAssertTrue(button.isHidden)
        controller.close()

        if let dir = ProcessInfo.processInfo.environment["BROWSER_CHOOSER_SHOWCASE_DIR"] {
            let shot = makeController(setup: WebLinkSetup(handlesWebLinks: { false }, useForWebLinks: { _ in }))
            let window = try XCTUnwrap(shot.window)
            window.appearance = NSAppearance(named: .darkAqua)
            window.setFrameOrigin(NSPoint(x: 80, y: 80))
            window.orderFrontRegardless()
            window.display()
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            let shotURL = URL(fileURLWithPath: dir + "/url-entry.png")
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-l", String(window.windowNumber), "-o", shotURL.path]
            try capture.run()
            capture.waitUntilExit()
            shot.close()
        }
    }

    @MainActor
    func testSetupWindowStartsQuietWhenWebLinksAlreadyOpenHere() throws {
        let setup = WebLinkSetup(handlesWebLinks: { true }, useForWebLinks: { _ in })
        let controller = makeController(setup: setup)
        let views = allSubviews(of: try XCTUnwrap(controller.window?.contentView))
        XCTAssertEqual(label(views, "setup-heading")?.stringValue, "You're set")
        XCTAssertTrue(button(views, "setup-use-web-links")?.isHidden == true)
        controller.close()
    }

    @MainActor
    func testSetupWindowKeepsTheButtonWhenTheChangeFails() throws {
        let setup = WebLinkSetup(
            handlesWebLinks: { false },
            useForWebLinks: { done in done("macOS said no") }
        )
        let controller = makeController(setup: setup)
        let views = allSubviews(of: try XCTUnwrap(controller.window?.contentView))
        let button = try XCTUnwrap(button(views, "setup-use-web-links"))
        button.performClick(nil)
        let error = try XCTUnwrap(label(views, "setup-error"))
        XCTAssertFalse(error.isHidden)
        XCTAssertEqual(error.stringValue, "macOS said no")
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(label(views, "setup-heading")?.stringValue, "Links still open in your old browser")
        controller.close()
    }

    @MainActor
    private func makeController(setup: WebLinkSetup) -> URLEntryWindowController {
        URLEntryWindowController(submit: { _ in }, settings: {}, closed: { _ in }, setup: setup)
    }

    @MainActor
    private func label(_ views: [NSView], _ identifier: String) -> NSTextField? {
        views.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == identifier }
    }

    @MainActor
    private func button(_ views: [NSView], _ identifier: String) -> NSButton? {
        views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == identifier }
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allSubviews(of: $0) }
    }
}
