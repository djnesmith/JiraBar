import XCTest
import AppKit
@testable import jiraBar

/// A transition Jira accepts puts the ticket key on the pasteboard; a refused one leaves it alone.
///
/// Runs against a private named pasteboard, so the test never touches the user's clipboard. What it
/// does not reach is the one line in `JiraClient.transitionIssue` that wraps the completion: that
/// method goes straight to Alamofire with no injectable session.
final class CopyKeyOnTransitionTests: XCTestCase {

    private var pasteboard: NSPasteboard!

    override func setUp() {
        super.setUp()
        pasteboard = NSPasteboard(name: NSPasteboard.Name("jirabar-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("before", forType: .string)
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
        pasteboard = nil
        super.tearDown()
    }

    private func run(_ result: JiraClient.TransitionResult) -> JiraClient.TransitionResult? {
        var passedOn: JiraClient.TransitionResult?
        JiraClient.copyingKeyOnSuccess(issueKey: "DATA-2063", pasteboard: pasteboard) {
            passedOn = $0
        }(result)
        return passedOn
    }

    func testSuccessCopiesExactlyTheKey() {
        let passedOn = run(.success)

        XCTAssertEqual(pasteboard.string(forType: .string), "DATA-2063")
        guard case .success = passedOn else { return XCTFail("success not passed on: \(String(describing: passedOn))") }
    }

    func testFailureLeavesThePasteboardAlone() {
        let passedOn = run(.failed(message: "Testers are required", fieldsAlreadyWritten: false))

        XCTAssertEqual(pasteboard.string(forType: .string), "before")
        guard case .failed(let message, false) = passedOn else {
            return XCTFail("failure not passed on: \(String(describing: passedOn))")
        }
        XCTAssertEqual(message, "Testers are required")
    }

    /// The fields PUT landed but the move did not: still not a transition, so still no copy.
    func testFailureAfterFieldsWereWrittenLeavesThePasteboardAlone() {
        _ = run(.failed(message: nil, fieldsAlreadyWritten: true))

        XCTAssertEqual(pasteboard.string(forType: .string), "before")
    }
}
