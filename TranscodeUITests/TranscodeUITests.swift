import XCTest

/// UI tests. Each saves screenshots into <repo>/Screenshots for the design review.
@MainActor
final class TranscodeUITests: XCTestCase {
    nonisolated static let screenshotDir: URL = {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let dir = repo.appendingPathComponent("Screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// A fixture the Open panel can reach (written by the core test suite / transcodectl).
    nonisolated static var fixture: URL? {
        let env = ProcessInfo.processInfo.environment["TRANSCODE_UITEST_FIXTURE"]
        let candidates = [env, "/tmp/TranscodeUITestFixtures/h264-1080p.mp4"].compactMap { $0 }
        return candidates.map { URL(fileURLWithPath: $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func launch(_ extra: [String] = [], dark: Bool = false, onboarding: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-resetState", "-ApplePersistenceIgnoreState", "YES"] + extra
        if !onboarding { app.launchArguments += ["-skipOnboarding", "YES"] }
        app.launchArguments += ["-AppleInterfaceStyle", dark ? "Dark" : "Light"]
        app.launch()
        return app
    }

    private func snap(_ app: XCUIApplication, _ name: String) {
        // Only ever capture Transcode's own window — never the whole screen.
        let window = app.windows.firstMatch
        guard window.waitForExistence(timeout: 5) else { return }
        let shot = window.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        try? shot.pngRepresentation.write(to: Self.screenshotDir.appendingPathComponent("\(name).png"))
    }

    func testEmptyStateLightAndDark() {
        var app = launch()
        XCTAssertTrue(app.buttons["choose-files"].waitForExistence(timeout: 10))
        snap(app, "01-empty-light")
        app.terminate()
        app = launch(dark: true)
        XCTAssertTrue(app.buttons["choose-files"].waitForExistence(timeout: 10))
        snap(app, "02-empty-dark")
    }

    func testOnboardingFlow() {
        let app = launch(onboarding: true)
        let welcome = app.windows["Welcome to Transcode"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        // Three pages: Return twice reaches the last one.
        for _ in 0..<2 {
            welcome.typeKey(.return, modifierFlags: [])
            sleep(1)
        }
        XCTAssertTrue(welcome.buttons["Start Converting"].waitForExistence(timeout: 5))
        welcome.buttons["Start Converting"].click()
        XCTAssertTrue(app.buttons["choose-files"].waitForExistence(timeout: 5))
    }

    func testAddConvertInspectAndCompare() throws {
        let fixture = try XCTUnwrap(Self.fixture, "Run Scripts/generate_fixtures.sh first")
        let app = launch()
        XCTAssertTrue(app.buttons["choose-files"].waitForExistence(timeout: 10))
        app.buttons["choose-files"].click()
        choose(fixture, in: app)

        let card = app.descendants(matching: .any)["job-card"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        sleep(2) // thumbnail + analysis
        snap(app, "07-queue-ready-light")

        // Size limit flow, in the FORMAT sheet.
        app.buttons["key-format"].click()
        XCTAssertTrue(app.buttons["Size limit"].waitForExistence(timeout: 5))
        app.buttons["Size limit"].click()
        sleep(1)
        snap(app, "08-target-size")
        app.buttons["Quality"].click()
        app.buttons["Done"].click()

        // Inspector.
        app.buttons["toggle-inspector"].click()
        XCTAssertTrue(app.otherElements["inspector"].waitForExistence(timeout: 5) || app.scrollViews.count > 0)
        sleep(2)
        snap(app, "09-inspector")
        app.buttons["toggle-inspector"].click()

        // Convert. The first save next to a file asks once for the folder.
        app.buttons["convert-all"].click()
        let allow = app.buttons["Allow"]
        if allow.waitForExistence(timeout: 5) { allow.click() }
        sleep(1)
        snap(app, "10-queue-running")
        let done = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS[c] 'smaller' OR label CONTAINS[c] 'larger' OR value CONTAINS[c] 'smaller' OR value CONTAINS[c] 'larger'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 60))
        snap(app, "11-completion")
    }

    func testDarkQueueAndUnsupported() throws {
        let fixture = try XCTUnwrap(Self.fixture)
        let mkv = fixture.deletingLastPathComponent().appendingPathComponent("unsupported.wmv")
        let app = launch(dark: true)
        XCTAssertTrue(app.buttons["choose-files"].waitForExistence(timeout: 10))
        app.buttons["choose-files"].click()
        choose(fixture, in: app)
        XCTAssertTrue(app.descendants(matching: .any)["job-card"].firstMatch.waitForExistence(timeout: 10))
        sleep(2)
        snap(app, "12-queue-dark")
        if FileManager.default.fileExists(atPath: mkv.path) {
            app.buttons["add-files"].click()
            choose(mkv, in: app)
            // SwiftUI text can expose its words as the label or the value.
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Windows Media' OR value CONTAINS 'Windows Media'"))
                .firstMatch.waitForExistence(timeout: 10))
            sleep(1)
            snap(app, "13-unsupported-file")
        }
    }

    func testSettingsTabs() {
        let app = launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.matching(NSPredicate(format: "title != 'Transcode'")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        for (i, tab) in ["General", "Performance", "Presets", "Notifications", "Updates", "Advanced", "About"].enumerated() {
            let button = settings.buttons[tab]
            if button.waitForExistence(timeout: 3) {
                button.click()
                sleep(1)
                let shot = settings.screenshot()
                try? shot.pngRepresentation.write(to: Self.screenshotDir.appendingPathComponent(String(format: "2%d-settings-%@.png", i, tab.lowercased())))
            }
        }
        XCTAssertTrue(app.staticTexts["about-version"].exists)
    }

    func testCapabilitiesSheet() {
        let app = launch()
        XCTAssertTrue(app.buttons["What can Transcode convert?"].waitForExistence(timeout: 10))
        app.buttons["What can Transcode convert?"].click()
        XCTAssertTrue(app.staticTexts["Video encoders"].waitForExistence(timeout: 10))
        sleep(1)
        snap(app, "14-capabilities")
    }

    /// Drives the Open panel: ⇧⌘G, type the path, Return, then Add.
    private func choose(_ url: URL, in app: XCUIApplication) {
        let panel = app.sheets.firstMatch.exists ? app.sheets.firstMatch : app.windows.firstMatch
        _ = panel.waitForExistence(timeout: 5)
        sleep(1)
        app.typeKey("g", modifierFlags: [.command, .shift])
        sleep(1)
        app.typeText(url.path)
        app.typeKey(.return, modifierFlags: [])
        sleep(1)
        let add = app.buttons["Add"]
        if add.waitForExistence(timeout: 3) { add.click() } else { app.typeKey(.return, modifierFlags: []) }
    }
}
