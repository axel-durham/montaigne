import XCTest

final class MontaigneUITests: XCTestCase {

    private let shotDir = "/tmp/montaigne-uitest-shots"

    override func setUpWithError() throws {
        continueAfterFailure = false
        try? FileManager.default.createDirectory(atPath: shotDir, withIntermediateDirectories: true)
    }

    private func saveShot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        let url = URL(fileURLWithPath: shotDir).appendingPathComponent("\(name).png")
        try? data.write(to: url)
    }

    private func swipeBackFromLeftEdge(in app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
        Thread.sleep(forTimeInterval: 0.8)
    }

    @MainActor
    func testExploreStoriesSubstackSwipeBackTabResetAndLists() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-seed-substack-writer"]
        app.launch()

        // Wait for Explore + RSS feeds to settle
        let exploreTitle = app.staticTexts["Explore"]
        XCTAssertTrue(exploreTitle.waitForExistence(timeout: 10), "Explore screen should load on launch")
        Thread.sleep(forTimeInterval: 4.0)
        saveShot("01_explore_initial")

        // 1. Verify non-publication Substack user (Corey Robin, posted today) shows at front of Stories strip
        let coreyStory = app.buttons["story_Corey"]
        let atlanticStory = app.buttons["story_Atlantic"]
        XCTAssertTrue(coreyStory.waitForExistence(timeout: 6), "Individual Substack writer story_Corey should exist in Stories strip")
        XCTAssertTrue(atlanticStory.waitForExistence(timeout: 6), "Atlantic story should exist in Stories strip")
        XCTAssertEqual(coreyStory.value as? String, "unviewed", "Fresh Substack writer story should start unviewed")
        XCTAssertLessThan(
            coreyStory.frame.minX,
            atlanticStory.frame.minX,
            "Fresh Substack writer post should appear BEFORE older magazine (Atlantic) in Stories strip"
        )

        // 2. Tap Corey Robin's story -> verify personal Substack user post opens
        coreyStory.tap()
        let writerPost = app.staticTexts["Notes on Political Economy and Personal Software"]
        XCTAssertTrue(writerPost.waitForExistence(timeout: 6), "Corey Robin's personal post should appear inside his Story playlist")
        Thread.sleep(forTimeInterval: 0.6)
        saveShot("02_writer_playlist")

        // 3. Test left-to-right swipe back from IssuePlaylistView -> Explore
        let publicationsHeader = app.staticTexts["Publications"]
        swipeBackFromLeftEdge(in: app)
        saveShot("03_after_swipe_back")
        XCTAssertTrue(publicationsHeader.waitForExistence(timeout: 5), "Left-to-right swipe from edge should pop back to Explore")

        // 4. Verify viewed story (Corey) is now marked viewed AND moved to the end (to the right of Atlantic)
        let coreyAfter = app.buttons["story_Corey"]
        let atlanticAfter = app.buttons["story_Atlantic"]
        XCTAssertEqual(coreyAfter.value as? String, "viewed", "Story should be marked viewed after opening")
        XCTAssertGreaterThan(
            coreyAfter.frame.minX,
            atlanticAfter.frame.minX,
            "Viewed story should move to the end of the Stories strip behind unviewed publications"
        )

        // Scroll Stories strip horizontally using its exact dynamic Y coordinate
        let stripY = (publicationsHeader.frame.maxY + 46) / app.frame.height
        let stripStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: stripY))
        let stripEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: stripY))
        stripStart.press(forDuration: 0.05, thenDragTo: stripEnd)
        Thread.sleep(forTimeInterval: 0.5)
        stripStart.press(forDuration: 0.05, thenDragTo: stripEnd)
        Thread.sleep(forTimeInterval: 0.5)
        saveShot("04_viewed_at_end_grayed")

        // Scroll Stories strip back to front
        stripEnd.press(forDuration: 0.05, thenDragTo: stripStart)
        Thread.sleep(forTimeInterval: 0.4)
        stripEnd.press(forDuration: 0.05, thenDragTo: stripStart)
        Thread.sleep(forTimeInterval: 0.5)

        // 5. Open Atlantic -> open an article -> swipe back from Reader -> tap Explore tab to return to main Explore
        if atlanticAfter.exists && atlanticAfter.isHittable {
            atlanticAfter.tap()
        } else {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'story_'")).firstMatch.tap()
        }
        Thread.sleep(forTimeInterval: 1.0)
        saveShot("05_atlantic_playlist")

        // Tap first article in the playlist (middle of screen)
        let articleTap = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        articleTap.tap()
        Thread.sleep(forTimeInterval: 1.5)
        saveShot("06_article_reader")

        // Swipe left-to-right from Reader -> back to IssuePlaylistView
        swipeBackFromLeftEdge(in: app)
        saveShot("07_after_reader_swipe_back")

        // Tap Explore tab at bottom while pushed inside IssuePlaylistView -> must pop back to main Explore!
        let exploreTab = app.buttons["tab_explore"]
        XCTAssertTrue(exploreTab.waitForExistence(timeout: 5), "Explore bottom tab should be visible")
        exploreTab.tap()
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(exploreTitle.waitForExistence(timeout: 5), "Tapping Explore at bottom should return to the main Explore page")
        XCTAssertTrue(app.staticTexts["Publications"].exists, "Main Explore Publications section should be visible")
        saveShot("08_explore_after_tab_reset")

        // 6. Verify Lists tab shows curated Lists ("To read"), NOT full magazine issues
        let listsTab = app.buttons["tab_lists"]
        listsTab.tap()
        XCTAssertTrue(app.staticTexts["Lists"].waitForExistence(timeout: 5), "Lists tab should open")
        XCTAssertTrue(app.staticTexts["To read"].waitForExistence(timeout: 5), "Starter 'To read' curated list should appear")
        saveShot("09_lists_tab")

        // 7. Return to Explore -> open Reading diary -> swipe left-to-right to return to Explore
        exploreTab.tap()
        XCTAssertTrue(publicationsHeader.waitForExistence(timeout: 5))
        app.staticTexts["Reading diary"].tap()
        XCTAssertTrue(app.staticTexts["Reading diary"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.6)
        saveShot("10_reading_diary")
        swipeBackFromLeftEdge(in: app)
        XCTAssertTrue(publicationsHeader.waitForExistence(timeout: 5), "Left-to-right swipe from Reading diary should return to Explore")
    }

    @MainActor
    func testNationalReviewTOCAndInlineFiguresReader() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-reparse-all-sfpl"]
        app.launch()

        let exploreTitle = app.staticTexts["Explore"]
        XCTAssertTrue(exploreTitle.waitForExistence(timeout: 15), "Explore should load")
        // Wait for all 4 cached SFPL PDFs (National Review, Atlantic, New Yorker, NYRB) to finish reparsing
        Thread.sleep(forTimeInterval: 55.0)
        saveShot("v3_01_explore_reparsed")

        // 1. Open National Review from Stories strip and verify clean TOC titles & authors
        let nrButton = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'story_' AND identifier CONTAINS[c] 'National'")).firstMatch
        if !nrButton.exists {
            let pubHeader = app.staticTexts["Publications"]
            let stripY = (pubHeader.frame.maxY + 46) / app.frame.height
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: stripY))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: stripY))
            start.press(forDuration: 0.05, thenDragTo: end)
            Thread.sleep(forTimeInterval: 0.6)
        }
        XCTAssertTrue(nrButton.waitForExistence(timeout: 8), "National Review story should exist")
        nrButton.tap()
        Thread.sleep(forTimeInterval: 1.0)
        saveShot("v3_02_nr_playlist_top")

        // Verify "The Long View" (split cleanly from "Rob Long") and "Sizing Up the 119th Congress" exist
        XCTAssertTrue(app.staticTexts["The Long View"].waitForExistence(timeout: 5), "The Long View should split cleanly from Rob Long")
        XCTAssertTrue(app.staticTexts["Sizing Up the 119th Congress"].exists, "Sizing Up the 119th Congress should exist")

        // Open "Sizing Up the 119th Congress" to verify drop-cap "On January 3, 2025..." + inline figure without BY caption
        app.staticTexts["Sizing Up the 119th Congress"].tap()
        Thread.sleep(forTimeInterval: 1.0)
        saveShot("v3_03_nr_sizing_up_reader")
        swipeBackFromLeftEdge(in: app)
        Thread.sleep(forTimeInterval: 0.6)

        // Scroll down to "Before the Gulag" and verify crisp inline figure without redundant issue cover banner
        app.swipeUp()
        Thread.sleep(forTimeInterval: 0.5)
        app.swipeUp()
        Thread.sleep(forTimeInterval: 0.5)
        if app.staticTexts["Before the Gulag"].waitForExistence(timeout: 3) {
            app.staticTexts["Before the Gulag"].tap()
            Thread.sleep(forTimeInterval: 1.0)
            saveShot("v3_04_nr_gulag_reader")
            swipeBackFromLeftEdge(in: app)
            Thread.sleep(forTimeInterval: 0.6)
        }

        let exploreTab = app.buttons["tab_explore"]
        if exploreTab.waitForExistence(timeout: 4) {
            exploreTab.tap()
            Thread.sleep(forTimeInterval: 0.8)
        }

        // 2. Open The Atlantic -> "An Execution Scenario" (verify zero WW/pepe/ene stutters & clean hero)
        let atlanticButton = app.buttons["story_Atlantic"]
        if atlanticButton.waitForExistence(timeout: 6) {
            atlanticButton.tap()
            Thread.sleep(forTimeInterval: 1.0)
            let execScenario = app.staticTexts["An Execution Scenario"]
            if execScenario.waitForExistence(timeout: 4) {
                execScenario.tap()
                Thread.sleep(forTimeInterval: 1.0)
                saveShot("v3_05_atlantic_exec_clean")
                app.swipeUp()
                Thread.sleep(forTimeInterval: 0.6)
                saveShot("v3_06_atlantic_exec_body")
                swipeBackFromLeftEdge(in: app)
                Thread.sleep(forTimeInterval: 0.6)
            }
            // Open "The Leopard’s Long Shadow" (or "A New Age of Sail") to verify inline figures + captions
            app.swipeUp()
            Thread.sleep(forTimeInterval: 0.5)
            let sail = app.staticTexts["A New Age of Sail"]
            if sail.waitForExistence(timeout: 3) {
                sail.tap()
                Thread.sleep(forTimeInterval: 1.0)
                saveShot("v3_07_atlantic_sail_top")
                app.swipeUp()
                Thread.sleep(forTimeInterval: 0.6)
                saveShot("v3_08_atlantic_sail_figure")
            }
        }
    }
}
