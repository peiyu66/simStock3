import XCTest

/// Real user-facing viewList, actual XCUITest taps, synthetic isolated source.
/// This is deliberately not a call to StockListNavigation.selectStock.
final class ForegroundPriceResponseUITests: XCTestCase {
    @MainActor func testPostCloseForegroundStockSelection() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--preview-ui-price-response"]
        app.launch()
        func row(_ id: String, _ name: String) -> XCUIElement {
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "\(id) \(name)")).firstMatch
        }
        let fast = row("FAST","甲測試")
        let same = row("SAME","乙測試")
        let slow = row("TEST","丙測試")
        XCTAssertTrue(fast.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(same.exists)
        XCTAssertTrue(slow.exists)
        let updating = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "查詢 Yahoo","Yahoo 查詢")).firstMatch
        XCTAssertTrue(updating.waitForExistence(timeout: 10), app.debugDescription)
        var durations: [Double] = []
        var requestedWhileUpdating = 0
        for (target,id) in [(slow,"TEST"),(same,"SAME"),(fast,"FAST"),(slow,"TEST")] {
            if updating.exists { requestedWhileUpdating += 1 }
            let start = ProcessInfo.processInfo.systemUptime
            print("UI_PRICE_REQUEST id=\(id) uptime=\(start)")
            target.tap()
            let selected = app.descendants(matching: .any)
                .matching(NSPredicate(format:"label == %@ AND value == %@", target.label, "已選取")).firstMatch
            XCTAssertTrue(selected.waitForExistence(timeout: 8), app.debugDescription)
            let elapsed=(ProcessInfo.processInfo.systemUptime-start)*1000
            durations.append(elapsed)
            print("UI_PRICE_SELECTED id=\(id) ms=\(elapsed) activeAfter=\(updating.exists)")
        }
        XCTAssertGreaterThan(requestedWhileUpdating, 0, "At least one real sidebar tap during source update")
        print("UI_PRICE_RESULTS activeRequests=\(requestedWhileUpdating) durations=\(durations)")
        waitForUpdateCompletion(app)
        app.terminate()
    }
    @MainActor private func waitForUpdateCompletion(_ app: XCUIApplication) {
        let button = app.buttons["更新此股股價"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 20), app.debugDescription)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 120), .completed, app.debugDescription)
        print("UI_PRICE_COMPLETE uptime=\(ProcessInfo.processInfo.systemUptime)")
    }

    @MainActor private func makeApp(_ flags: [String]) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--preview-ui-price-response"] + flags
        app.launch()
        return app
    }

    @MainActor private func tapRealRow(_ app: XCUIApplication, label: String, id: String) {
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let start = ProcessInfo.processInfo.systemUptime
        print("UI_PRICE_REQUEST id=\(id) uptime=\(start)")
        row.tap()
        let selected = app.descendants(matching: .any)
            .matching(NSPredicate(format:"label == %@ AND value == %@", label, "已選取")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 12))
        print("UI_PRICE_SELECTED id=\(id) ms=\((ProcessInfo.processInfo.systemUptime-start)*1000)")
    }

    @MainActor func testIntradayForegroundNavigation() {
        let app = makeApp(["--fixture-intraday"])
        let updating = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "查詢 Yahoo")).firstMatch
        XCTAssertTrue(updating.waitForExistence(timeout: 25), app.debugDescription)
        tapRealRow(app, label: "SAME 乙測試", id: "SAME")
        tapRealRow(app, label: "FAST 甲測試", id: "FAST")
        tapRealRow(app, label: "TEST 丙測試", id: "TEST")
        waitForUpdateCompletion(app)
        app.terminate()
    }

    @MainActor func testSingleStockForegroundNavigation() {
        let app = makeApp(["--fixture-intraday"])
        let button = app.buttons["更新此股股價"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 25), app.debugDescription)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 90), .completed, app.debugDescription)
        // The real single-stock toolbar action, not an injected call.
        tapRealRow(app, label: "TEST 丙測試", id: "TEST")
        button.tap()
        let updating = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "查詢", "重算")).firstMatch
        XCTAssertTrue(updating.waitForExistence(timeout: 20), app.debugDescription)
        tapRealRow(app, label: "SAME 乙測試", id: "SAME")
        tapRealRow(app, label: "FAST 甲測試", id: "FAST")
        waitForUpdateCompletion(app)
        app.terminate()
    }

    @MainActor func testHistoricalRecoveryForegroundNavigation() {
        let app = makeApp(["--fixture-historical"])
        let updating = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "查詢 Yahoo")).firstMatch
        XCTAssertTrue(updating.waitForExistence(timeout: 30), app.debugDescription)
        tapRealRow(app, label: "SAME 乙測試", id: "SAME")
        tapRealRow(app, label: "FAST 甲測試", id: "FAST")
        tapRealRow(app, label: "TEST 丙測試", id: "TEST")
        // Actual normal recovery status, not a synthetic test-only control.
        let recovery = app.descendants(matching: .any)
            .matching(NSPredicate(format:"label CONTAINS %@", "重算")).firstMatch
        if recovery.waitForExistence(timeout: 20) {
            tapRealRow(app, label: "SAME 乙測試", id: "SAME")
        }
        waitForUpdateCompletion(app)
        app.terminate()
    }
}
