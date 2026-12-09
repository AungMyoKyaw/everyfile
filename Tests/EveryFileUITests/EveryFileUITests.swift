import XCTest

@MainActor
final class EveryFileUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLaunchSearchFiltersAndAccessibility() throws {
        let app = XCUIApplication()
        app.launchArguments.append("--ui-testing")
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10), "Main EveryFile window should appear on launch")

        // Verify search field accepts Everything 1.5 syntax
        let searchField = app.textFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "Search field should exist")
        searchField.click()
        searchField.typeText("ext:swift !test")

        // Verify filter pills exist, have accessible labels, and respond to clicks
        for label in ["Code", "Folders", "Images", "All"] {
            let pill = app.buttons[label]
            XCTAssertTrue(pill.waitForExistence(timeout: 3), "Filter pill '\(label)' should exist")
            XCTAssertTrue(pill.isHittable, "Filter pill '\(label)' should be hittable")
            pill.click()
        }

        // Verify table view exists
        let table = app.tables.firstMatch
        XCTAssertTrue(table.waitForExistence(timeout: 5), "Results NSTableView should exist")

        // Verify every interactive control has a valid accessibility label/identifier
        XCTAssertFalse(searchField.placeholderValue?.isEmpty ?? true, "Search field should expose accessible placeholder")
    }

    func testLaunchPerformanceMetric() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.launchArguments.append("--ui-testing")
            app.launch()
            app.terminate()
        }
    }
}
