import XCTest
@testable import Payghaam

/// The document the webview loads and the taps the bridge accepts. The
/// webview itself enforces the CSP, so these pin that it is there, first, and
/// that only our script carries the nonce.
final class InAppHTMLTests: XCTestCase {
    private let studioDoc = """
    <!DOCTYPE html><html dir="rtl"><head><meta charset="utf-8"><style>.x{}</style></head>\
    <body><div class="pg-overlay" data-pg-dismiss="true"><button data-pg-action="close">x</button></div></body></html>
    """

    func testCSPIsTheFirstThingInHead() {
        let out = InAppHTML.prepare(studioDoc, language: "ar", nonce: "N1")
        let head = out.range(of: "<head>")!
        XCTAssertTrue(out[head.upperBound...].hasPrefix("<meta http-equiv=\"Content-Security-Policy\""))
        XCTAssertTrue(out.contains("script-src 'nonce-N1'"))
        XCTAssertTrue(out.contains("default-src 'none'"))
    }

    func testBridgeRunsAtTheEndOfBodyWithTheNonce() {
        let out = InAppHTML.prepare(studioDoc, language: nil, nonce: "N2")
        let script = out.range(of: "<script nonce=\"N2\">")!
        let bodyEnd = out.range(of: "</body>")!
        XCTAssertLessThan(script.lowerBound, bodyEnd.lowerBound)
        XCTAssertGreaterThan(script.lowerBound, out.range(of: "pg-overlay")!.lowerBound)
    }

    func testMessageScriptsGetNoNonce() {
        let hostile = "<html><head></head><body><script>alert(1)</script><img src=x onerror=alert(2)></body></html>"
        let out = InAppHTML.prepare(hostile, language: nil, nonce: "N3")
        XCTAssertTrue(out.contains("<script>alert(1)</script>"), "left as-is; the CSP is what blocks it")
        XCTAssertEqual(out.components(separatedBy: "nonce=\"N3\"").count - 1, 1)
    }

    func testFragmentIsWrappedAndRTLForArabic() {
        let out = InAppHTML.prepare("<p>مرحبا</p>", language: "ar-SA", nonce: "N")
        XCTAssertTrue(out.hasPrefix("<!DOCTYPE html><html dir=\"rtl\">"))
        XCTAssertTrue(out.contains("viewport-fit=cover"))
        XCTAssertFalse(InAppHTML.prepare("<p>hi</p>", language: "en", nonce: "N").contains("dir=\"rtl\""))
    }

    func testBridgeReadsAButtonsActionList() {
        let click = InAppAction([
            "action": "click",
            "buttonId": "cta",
            "actions": [
                ["type": "add_tag", "key": "plan", "value": "pro"],
                ["type": "remove_tag", "key": "trial"],
                ["type": "track_event", "name": "upgrade_tapped"],
                ["type": "open_url", "url": "myapp://pro"],
                ["type": "request_push"],
            ],
        ])
        XCTAssertEqual(click, .click(buttonId: "cta", steps: [
            .addTag(key: "plan", value: "pro"),
            .removeTag(key: "trial"),
            .trackEvent(name: "upgrade_tapped"),
            .openUrl(URL(string: "myapp://pro")!),
            .requestPush,
        ]))
        // A button with no actions only closes.
        XCTAssertEqual(InAppAction(["action": "click", "buttonId": "  "]), .click(buttonId: nil, steps: []))
        XCTAssertEqual(InAppAction(["action": "timeout"]), .timeout)
    }

    func testUnsafeOrUnknownStepsAreDroppedAndTheRestRun() {
        let click = InAppAction([
            "action": "click",
            "actions": [
                ["type": "eval", "code": "x"],
                ["type": "add_tag"],
                ["type": "open_url", "url": "javascript:alert(1)"],
                ["type": "open_url", "url": "file:///etc/hosts"],
                ["type": "track_event", "name": "kept"],
            ],
        ])
        XCTAssertEqual(click, .click(buttonId: nil, steps: [.trackEvent(name: "kept")]))
        XCTAssertNil(InAppAction(["action": "eval"]))
    }

    func testBridgeScriptHandlesBothButtonFormsAndTheTimer() {
        let script = InAppHTML.bridgeScript(nonce: "N")
        XCTAssertTrue(script.contains("[data-pg-actions], [data-pg-action]"))
        XCTAssertTrue(script.contains("data-pg-auto-dismiss"))
    }
}
