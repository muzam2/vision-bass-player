import XCTest

/// End-to-end checks run in the visionOS simulator by `.github/workflows/e2e-tests.yml`.
///
/// The simulator lives on a cloud runner, so the owner's LAN servers are out of reach. The
/// workflow stands in where it can: a Samba share on the runner for the NAS path (the same
/// libsmbclient code the headset runs), the real YouTube for the YouTube path, and Plex via
/// plex.tv remote access when a token is supplied (`TEST_RUNNER_E2E_PLEX_TOKEN`). Each test
/// ends with a screenshot attachment and a liveness check of the app process.
final class E2ETests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: - Helpers

    private func launch(screen: String, extra: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        var launchEnv = ["BASSPLAYER_UITEST": "1", "BASSPLAYER_SCREEN": screen]
        launchEnv.merge(extra) { $1 }
        app.launchEnvironment = launchEnv
        app.launch()
        // Cold launches on the hosted runner's visionOS simulator can take minutes (no GPU);
        // wait for the first drawn control before any test-specific timeout starts.
        _ = app.buttons.firstMatch.waitForExistence(timeout: 240)
        return app
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func firstCard(in app: XCUIApplication, timeout: TimeInterval) -> XCUIElement {
        let card = app.descendants(matching: .any).matching(identifier: "card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: timeout), "no media card appeared within \(Int(timeout)) s")
        return card
    }

    /// Waits for the player's status chip, lets playback run, then checks the process is still
    /// alive and reports what the chip said.
    private func expectPlayback(_ app: XCUIApplication, name: String, chipTimeout: TimeInterval = 60) throws {
        let chip = app.descendants(matching: .any).matching(identifier: "statusChip").firstMatch
        let appeared = chip.waitForExistence(timeout: chipTimeout)
        attach(app, "\(name)-player")
        if !appeared {
            let text = app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
            if text.localizedCaseInsensitiveContains("not a bot") || text.localizedCaseInsensitiveContains("isn't a bot") {
                throw XCTSkip("\(name): YouTube bot-checked the runner's IP at playback: \(text.prefix(200))")
            }
            print("E2E \(name): screen text without player chip: \(text.prefix(400))")
        }
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app is no longer running (crash?)")
        XCTAssertTrue(appeared, "\(name): the player chip never appeared")
        sleep(15)
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app died during playback")
        attach(app, "\(name)-player-15s")
        let label = chip.label
        print("E2E \(name): chip = \(label)")
        XCTAssertTrue(label.contains("FFmpeg") || label.contains("AVPlayer"), "\(name): chip shows no backend: \(label)")
        // Soft signal, recorded not asserted: the bass tap only engages once audio is flowing.
        if !label.contains("Bass tap ·") { print("E2E \(name): bass tap not engaged after 15 s") }
    }

    // MARK: - Tests

    func testTabsRender() {
        let app = launch(screen: "home", extra: ["BASSPLAYER_DEMO": "1"])
        XCTAssertTrue(app.staticTexts["Continue watching"].waitForExistence(timeout: 20))
        attach(app, "home")
        for tab in ["Jellyfin", "Plex", "Nuvio", "YouTube", "NAS", "PlayStation", "Settings"] {
            let button = app.buttons[tab].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "tab \(tab) missing")
            button.tap()
            sleep(2)
            attach(app, tab.lowercased())
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testYouTubeSearchAndPlay() throws {
        // The search is issued from the launch environment: XCUITest typing into the visionOS
        // simulator's SwiftUI text fields proved unreliable.
        let app = launch(screen: "youtube", extra: ["BASSPLAYER_E2E_YT_QUERY": "big buck bunny 4k 60fps"])
        attach(app, "youtube-searching")
        let card = app.descendants(matching: .any).matching(identifier: "card").firstMatch
        if !card.waitForExistence(timeout: 45) {
            attach(app, "youtube-no-results")
            let banner = app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
            if banner.localizedCaseInsensitiveContains("bot") || banner.localizedCaseInsensitiveContains("confirm") {
                throw XCTSkip("YouTube bot-checked the runner's IP: \(banner.prefix(200))")
            }
            XCTFail("no media card appeared within 45 s; screen: \(banner.prefix(300))")
            return
        }
        attach(app, "youtube-results")
        card.tap()
        try expectPlayback(app, name: "youtube")
    }

    func testNASBrowseAndPlay() throws {
        try playNASSample(name: "nas", extra: [:], expectMode: "display-link", stalls: false)
    }

    /// The same file with timestamped frame pacing (Settings → Diagnostics on a device; the
    /// launch environment here): the pump must start, keep handing frames to the renderer and
    /// say so in its `render:` line.
    func testNASPlayTimestamped() throws {
        try playNASSample(name: "nas-timestamped", extra: ["BASSPLAYER_PACING": "timestamped"], expectMode: "timestamped", stalls: false)
    }

    /// Both modes with the stall test on (main thread blocked 200 ms every 2 s). The numbers
    /// are printed for the record; a simulator says nothing about smoothness on the headset.
    func testNASPlayDisplayLinkUnderStalls() throws {
        try playNASSample(name: "nas-display-link-stalls", extra: ["BASSPLAYER_PACING": "display-link", "BASSPLAYER_STALL_TEST": "1"],
                          expectMode: "display-link", stalls: true)
    }

    func testNASPlayTimestampedUnderStalls() throws {
        try playNASSample(name: "nas-timestamped-stalls", extra: ["BASSPLAYER_PACING": "timestamped", "BASSPLAYER_STALL_TEST": "1"],
                          expectMode: "timestamped", stalls: true)
    }

    /// What the player's pacing probe says: "mode=<mode> handed=<frames> render=<last render: line>".
    private func pacingProbe(_ app: XCUIApplication) -> (mode: String, handed: Int, render: String, raw: String)? {
        let probe = app.descendants(matching: .any).matching(identifier: "pacingProbe").firstMatch
        guard probe.waitForExistence(timeout: 10) else { return nil }
        let raw = probe.label
        func field(_ key: String, upTo end: String?) -> String {
            guard let start = raw.range(of: key + "=") else { return "" }
            let rest = raw[start.upperBound...]
            if let end, let stop = rest.range(of: " " + end + "=") { return String(rest[..<stop.lowerBound]) }
            return String(rest)
        }
        return (field("mode", upTo: "handed"), Int(field("handed", upTo: "render")) ?? -1, field("render", upTo: nil), raw)
    }

    private func playNASSample(name: String, extra: [String: String], expectMode: String, stalls: Bool) throws {
        guard let host = env["E2E_SMB_HOST"], !host.isEmpty else {
            throw XCTSkip("E2E_SMB_HOST not set; the workflow starts a Samba share and sets it")
        }
        let share = env["E2E_SMB_SHARE"] ?? "video"
        let file = env["E2E_SMB_FILE"] ?? "sample.mp4"

        var launchExtra = ["BASSPLAYER_E2E_NAS_HOST": host]
        launchExtra.merge(extra) { $1 }
        let app = launch(screen: "nas", extra: launchExtra)
        let row = app.staticTexts["CI"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), "pre-seeded share not listed")
        attach(app, "\(name)-shares-list")
        row.tap()
        let shareRow = app.staticTexts[share].firstMatch
        XCTAssertTrue(shareRow.waitForExistence(timeout: 30), "host-only address did not list the share '\(share)'")
        attach(app, "\(name)-shares")
        shareRow.tap()
        let fileRow = app.staticTexts[file].firstMatch
        XCTAssertTrue(fileRow.waitForExistence(timeout: 30), "file '\(file)' not listed in the share")
        attach(app, "\(name)-files")
        fileRow.tap()
        try expectPlayback(app, name: name)

        // Frame pacing: which mode ran, and that frames kept reaching the renderer.
        guard let first = pacingProbe(app) else {
            XCTFail("\(name): no pacing probe on the player")
            return
        }
        // The player writes a `render:` line every 10 s while it is playing.
        var second = first
        for _ in 0 ..< 15 {
            sleep(2)
            second = pacingProbe(app) ?? second
            if second.render.hasPrefix("render:") { break }
        }
        print("E2E \(name): pacing mode=\(second.mode) handed \(first.handed) → \(second.handed)")
        print("E2E \(name): \(second.render)")
        XCTAssertEqual(second.mode, expectMode, "\(name): wrong presentation mode: \(second.raw.prefix(200))")
        XCTAssertGreaterThan(second.handed, first.handed, "\(name): no frames reached the renderer while waiting: \(second.raw.prefix(200))")
        XCTAssertTrue(second.render.hasPrefix("render: mode \(expectMode)"), "\(name): no render: line for this mode yet: \(second.render.prefix(200))")
        if stalls {
            XCTAssertTrue(second.render.contains("stall test:"), "\(name): the stall test did not run: \(second.render.prefix(400))")
        }
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app died")
    }

    func testPlexLibraryAndPlay() throws {
        guard let token = env["E2E_PLEX_TOKEN"], !token.isEmpty else {
            throw XCTSkip("E2E_PLEX_TOKEN not set (repository secret PLEX_TOKEN); Plex test skipped")
        }
        let app = launch(screen: "plex", extra: ["BASSPLAYER_PLEX_TOKEN": token])
        let find = app.buttons["Find my servers"].firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 20), "Plex 'Find my servers' button missing (token not accepted?)")
        find.tap()
        attach(app, "plex-discovering")
        // Series cards open an episode page, so switch to Library and play from the Movies filter.
        let libraryTab = app.buttons["Library"].firstMatch
        if libraryTab.waitForExistence(timeout: 30) { libraryTab.tap() }
        let movies = app.buttons["Movies"].firstMatch
        if movies.waitForExistence(timeout: 30) { movies.tap() }
        let card = firstCard(in: app, timeout: 120)
        attach(app, "plex-library")
        card.tap()
        let playBtn = app.buttons["detailPlayButton"].firstMatch
        if playBtn.waitForExistence(timeout: 10) { playBtn.tap() }
        try expectPlayback(app, name: "plex", chipTimeout: 120)
    }
}
