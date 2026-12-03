import XCTest
@testable import Codenotch

/// AGY's status line saves the Gemini quota to a file; these hold the reading
/// of that file to what AGY reported, and the fetch to reading nothing else
/// while it is there.
final class AntigravityStatusLineQuotaTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-02T15:00:00Z")!

    private func parse(_ json: String) throws -> AntigravityStatusLineQuota.Reading {
        try AntigravityStatusLineQuota.parse(Data(json.utf8), now: now)
    }

    private func window(_ reading: AntigravityStatusLineQuota.Reading, _ id: String) -> LimitWindow? {
        reading.windows.first { $0.id == id }
    }

    private let both = """
    {"observedAt":"2026-12-02T14:51:20Z","gemini":{
      "fiveHour":{"remainingFraction":0.82,"resetsAt":"2026-12-02T17:27:38Z"},
      "weekly":{"remainingFraction":0.89,"resetsAt":"2026-12-08T21:23:42Z"}}}
    """

    // MARK: - The file as AGY writes it

    func testBothWindowsAreReadAsTheGeminiFamily() throws {
        let reading = try parse(both)
        XCTAssertEqual(reading.observedAt, ISO8601DateFormatter().date(from: "2026-12-02T14:51:20Z"))
        XCTAssertEqual(reading.windows.map(\.id), ["gemini-hourly", "gemini-weekly"])

        let hourly = try XCTUnwrap(window(reading, "gemini-hourly"))
        XCTAssertEqual(hourly.usedFraction ?? -1, 0.18, accuracy: 1e-9)
        XCTAssertEqual(hourly.resetsAt, ISO8601DateFormatter().date(from: "2026-12-02T17:27:38Z"))
        XCTAssertEqual(hourly.duration, 5 * 3600)

        let weekly = try XCTUnwrap(window(reading, "gemini-weekly"))
        XCTAssertEqual(weekly.usedFraction ?? -1, 0.11, accuracy: 1e-9)
        XCTAssertEqual(weekly.duration, 7 * 86400)
    }

    /// Nothing left is a reading — the one that most needs to be shown.
    func testZeroRemainingIsASpentAllowanceNotAMissingOne() throws {
        let reading = try parse("""
        {"observedAt":"2026-12-02T14:51:20Z","gemini":{
          "fiveHour":{"remainingFraction":0,"resetsAt":"2026-12-02T17:27:38Z"}}}
        """)
        XCTAssertEqual(window(reading, "gemini-hourly")?.usedFraction, 1)
    }

    func testAMissingWindowLeavesTheOther() throws {
        let reading = try parse("""
        {"observedAt":"2026-12-02T14:51:20Z","gemini":{
          "weekly":{"remainingFraction":0.5,"resetsAt":"2026-12-08T21:23:42Z"}}}
        """)
        XCTAssertEqual(reading.windows.map(\.id), ["gemini-weekly"])
    }

    func testNoGeminiObjectIsAnEmptyReadingNotABrokenFile() throws {
        let reading = try parse(#"{"observedAt":"2026-12-02T14:51:20Z"}"#)
        XCTAssertTrue(reading.windows.isEmpty)
    }

    func testInvalidFractionsAreLeftOut() throws {
        for value in ["\"0.5\"", "1.5", "-0.1", "true", "null", "{}"] {
            let reading = try parse("""
            {"observedAt":"2026-12-02T14:51:20Z","gemini":{
              "fiveHour":{"remainingFraction":\(value),"resetsAt":"2026-12-02T17:27:38Z"},
              "weekly":{"remainingFraction":0.89,"resetsAt":"2026-12-08T21:23:42Z"}}}
            """)
            XCTAssertEqual(reading.windows.map(\.id), ["gemini-weekly"], "remainingFraction \(value)")
        }
    }

    /// Only `gemini` is Gemini. A third-party group written beside it is a
    /// different allowance and must not reach the Gemini ring.
    func testAnotherFamilyInTheFileIsNotReadAsGemini() throws {
        let reading = try parse("""
        {"observedAt":"2026-12-02T14:51:20Z",
         "thirdParty":{"fiveHour":{"remainingFraction":0.1,"resetsAt":"2026-12-02T17:27:38Z"}},
         "fiveHour":{"remainingFraction":0.2,"resetsAt":"2026-12-02T17:27:38Z"}}
        """)
        XCTAssertTrue(reading.windows.isEmpty)
    }

    // MARK: - Reset times

    func testAMissingResetTimeStillShowsTheRemainingFraction() throws {
        let reading = try parse("""
        {"observedAt":"2026-12-02T14:51:20Z","gemini":{"fiveHour":{"remainingFraction":0.82}}}
        """)
        let hourly = try XCTUnwrap(window(reading, "gemini-hourly"))
        XCTAssertNil(hourly.resetsAt)
        XCTAssertEqual(hourly.usedFraction ?? -1, 0.18, accuracy: 1e-9)
    }

    func testAnUnreadableResetTimeIsTreatedAsMissing() throws {
        let reading = try parse("""
        {"observedAt":"2026-12-02T14:51:20Z","gemini":{"fiveHour":{"remainingFraction":0.82,"resetsAt":"soon"}}}
        """)
        XCTAssertNil(try XCTUnwrap(window(reading, "gemini-hourly")).resetsAt)
    }

    /// The number belongs to a period that has ended.
    func testAWindowThatHasResetSinceIsLeftOut() throws {
        let reading = try parse("""
        {"observedAt":"2026-12-02T09:00:00Z","gemini":{
          "fiveHour":{"remainingFraction":0.1,"resetsAt":"2026-12-02T14:00:00Z"},
          "weekly":{"remainingFraction":0.89,"resetsAt":"2026-12-08T21:23:42Z"}}}
        """)
        XCTAssertEqual(reading.windows.map(\.id), ["gemini-weekly"])
    }

    func testAWindowWithNoResetOlderThanItsLengthIsLeftOut() throws {
        let reading = try parse("""
        {"observedAt":"2026-12-02T09:00:00Z","gemini":{
          "fiveHour":{"remainingFraction":0.1},
          "weekly":{"remainingFraction":0.89}}}
        """)
        XCTAssertEqual(reading.windows.map(\.id), ["gemini-weekly"])
    }

    // MARK: - Files that cannot be used

    func testAFileThatCannotBeUsedThrows() {
        let broken = [
            "",
            "{",
            "[]",
            #"{"gemini":{"fiveHour":{"remainingFraction":0.8}}}"#,
            #"{"observedAt":"yesterday","gemini":{}}"#,
            #"{"observedAt":"2026-12-03T15:00:00Z","gemini":{}}"#,
        ]
        for json in broken {
            XCTAssertThrowsError(try parse(json), json) { error in
                XCTAssertEqual(error as? AntigravityStatusLineQuota.Failure, .malformed)
            }
        }
    }

    func testNoFileIsNoReading() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenotch-missing-\(UUID().uuidString).json")
        XCTAssertNil(try AntigravityStatusLineQuota.read(at: missing))
    }

    func testTheDefaultLocationIsUnderTheUsersApplicationSupport() {
        let url = AntigravityStatusLineQuota.defaultURL
        XCTAssertEqual(url.lastPathComponent, "antigravity-quota.json")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "Codenotch")
        XCTAssertTrue(url.path.hasPrefix(NSHomeDirectory()) || url.path.contains("/Library/Application Support/"))
    }
}

/// The fetch, with the status line's file in place.
final class AntigravityStatusLineFetchTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("antigravity-quota.json") }

    private let modelKey = "antigravityHeadlineModel"
    private let limitKey = "antigravityHeadlineLimit"
    private var savedPreferences: [String: String?] = [:]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenotch-statusline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        CountingStub.reset()
        // The route and the headline both follow these two settings, and the
        // developer's own may say anything; each test starts from Gemini,
        // Automatic.
        for key in [modelKey, limitKey] {
            savedPreferences[key] = UserDefaults.standard.string(forKey: key)
        }
        choose(.gemini)
        choose(.automatic)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        for (key, value) in savedPreferences {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private func choose(_ model: AntigravityHeadlineModel) {
        UserDefaults.standard.set(model.rawValue, forKey: modelKey)
    }

    private func choose(_ limit: AntigravityHeadlineLimit) {
        UserDefaults.standard.set(limit.rawValue, forKey: limitKey)
    }

    private let missingText = L10n.t("No reading — AGY's status line has not saved one yet")
    private let brokenText = L10n.t("No reading — AGY's status line file is unreadable")

    private func write(_ json: String) throws {
        try Data(json.utf8).write(to: file)
    }

    private func stamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    private func freshFile(observedAgo: TimeInterval = 60) -> String {
        let now = Date()
        return """
        {"observedAt":"\(stamp(now.addingTimeInterval(-observedAgo)))","gemini":{
          "fiveHour":{"remainingFraction":0.82,"resetsAt":"\(stamp(now.addingTimeInterval(3600)))"},
          "weekly":{"remainingFraction":0.89,"resetsAt":"\(stamp(now.addingTimeInterval(5 * 86400)))"}}}
        """
    }

    private func withPreferredModel<T>(_ model: AntigravityHeadlineModel,
                                       _ body: () async throws -> T) async rethrows -> T {
        choose(model)
        return try await body()
    }

    private func expectNoReading(_ expected: String, from provider: AntigravityProvider,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await provider.fetchSnapshot()
            XCTFail("expected no reading", file: file, line: line)
        } catch UsageProviderError.nothingMetered(let why) {
            XCTAssertEqual(why, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    private func provider(profile: AntigravityProfile = .default(),
                          bridge: BridgeCalls,
                          answer: [LimitWindow]? = nil) -> AntigravityProvider {
        AntigravityProvider(profile: profile,
                            session: CountingStub.session(),
                            localQuota: { bridge.called(); return answer },
                            statusLineQuotaURL: file)
    }

    /// The whole point: the file answers, and neither the language server
    /// (which holds Antigravity's login) nor Google is asked. The keychain read
    /// sits behind both, so it is not reached either.
    func testTheFileAnswersBeforeAnyOtherSource() async throws {
        try write(freshFile())
        let bridge = BridgeCalls()
        let snapshot = try await withPreferredModel(.gemini) {
            try await provider(bridge: bridge).fetchSnapshot()
        }

        XCTAssertEqual(snapshot.windows.map(\.id), ["gemini-hourly", "gemini-weekly"])
        XCTAssertEqual(snapshot.headlineID, "gemini-hourly",
                       "the more used of the two is the headline, as with every other source")
        XCTAssertEqual(snapshot.weeklyID, "gemini-weekly")
        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(snapshot.fidelity, .official)
        XCTAssertEqual(bridge.count, 0, "the language server was asked")
        XCTAssertEqual(CountingStub.requestCount, 0, "Google was asked")
    }

    func testAnOldReadingIsShownAsOfWhenItWasTaken() async throws {
        try write(freshFile(observedAgo: 3600))
        let bridge = BridgeCalls()
        let snapshot = try await withPreferredModel(.gemini) {
            try await provider(bridge: bridge).fetchSnapshot()
        }

        XCTAssertEqual(snapshot.windows.map(\.id), ["gemini-hourly", "gemini-weekly"])
        let since = try XCTUnwrap(snapshot.status.staleSince)
        XCTAssertEqual(since.timeIntervalSinceNow, -3600, accuracy: 5)
        XCTAssertEqual(bridge.count, 0)
    }

    /// Nothing current in the file: the ring says so, and nothing else is
    /// asked to fill it.
    func testAReadingWithNothingCurrentSaysSo() async throws {
        try write(#"{"observedAt":"\#(stamp(Date()))","gemini":{}}"#)
        let bridge = BridgeCalls()
        let snapshot = try await withPreferredModel(.gemini) {
            try await provider(bridge: bridge).fetchSnapshot()
        }

        XCTAssertEqual(snapshot.headlineID, AntigravityProvider.unavailableWindowID)
        XCTAssertNil(snapshot.weeklyID)
        XCTAssertEqual(bridge.count, 0)
        XCTAssertEqual(CountingStub.requestCount, 0)
    }

    /// Broken, unopenable, or not there yet: each is no reading, said as such,
    /// and none of them sends the fetch to the token, the language server or
    /// Google. `nothingMetered` is what makes the store drop a remembered
    /// reading rather than re-show it.
    func testABrokenFileIsNoReadingNotReplacedByTheToken() async throws {
        try write("{ not json")
        let bridge = BridgeCalls()
        await expectNoReading(brokenText, from: provider(bridge: bridge, answer: geminiAnswer))
        XCTAssertEqual(bridge.count, 0)
        XCTAssertEqual(CountingStub.requestCount, 0)
    }

    func testAFileThatCannotBeOpenedIsNoReading() async throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let bridge = BridgeCalls()
        await expectNoReading(brokenText, from: provider(bridge: bridge, answer: geminiAnswer))
        XCTAssertEqual(bridge.count, 0)
        XCTAssertEqual(CountingStub.requestCount, 0)
    }

    func testWithoutTheFileNothingElseIsAsked() async throws {
        let bridge = BridgeCalls()
        await expectNoReading(missingText, from: provider(bridge: bridge, answer: geminiAnswer))
        XCTAssertEqual(bridge.count, 0, "the language server was asked")
        XCTAssertEqual(CountingStub.requestCount, 0, "Google was asked")
    }

    private let geminiAnswer = [LimitWindow(id: "gemini-weekly", label: "Weekly", usedFraction: 0.2)]

    /// The file carries Gemini only. A reader who chose the third-party family
    /// keeps the source that reports it.
    func testAThirdPartyReaderIsNotAnsweredFromTheFile() async throws {
        try write(freshFile())
        let bridge = BridgeCalls()
        let thirdParty = [LimitWindow(id: "3p-weekly", label: "Weekly", usedFraction: 0.3,
                                      duration: 7 * 86400)]
        let snapshot = try await withPreferredModel(.thirdParty) {
            try await provider(bridge: bridge, answer: thirdParty).fetchSnapshot()
        }

        XCTAssertEqual(bridge.count, 1)
        XCTAssertEqual(snapshot.windows.map(\.id), ["3p-weekly"])
        XCTAssertEqual(snapshot.headlineID, "3p-weekly")
    }

    /// Given no file location — which the app never does for the default
    /// profile — the earlier sources are still what is asked.
    func testWithoutTheRouteTheOtherSourcesAreAsked() async throws {
        let bridge = BridgeCalls()
        let unrouted = AntigravityProvider(session: CountingStub.session(),
                                           localQuota: { bridge.called(); return self.geminiAnswer })
        XCTAssertFalse(unrouted.readsStatusLine)
        let snapshot = try await unrouted.fetchSnapshot()

        XCTAssertEqual(bridge.count, 1)
        XCTAssertEqual(snapshot.windows.map(\.id), ["gemini-weekly"])
    }

    // MARK: - The limit chosen in Settings

    private func onlyWeekly(fraction: Double = 0.4) -> String {
        """
        {"observedAt":"\(stamp(Date()))","gemini":{
          "weekly":{"remainingFraction":\(fraction),"resetsAt":"\(stamp(Date().addingTimeInterval(5 * 86400)))"}}}
        """
    }

    /// Five hours chosen, and the file has no five-hour value: the ring reads
    /// "no reading" under that name, not the weekly figure. Weekly stays in
    /// the details and on its own ring.
    func testAChosenFiveHourLimitWithNoValueReadsNothingUnderItsName() async throws {
        choose(.fiveHour)
        try write(onlyWeekly())
        let snapshot = try await provider(bridge: BridgeCalls()).fetchSnapshot()

        let headline = try XCTUnwrap(snapshot.headline)
        XCTAssertEqual(headline.id, "gemini-hourly")
        XCTAssertEqual(headline.label, L10n.t("5-hour Limit"))
        XCTAssertNil(headline.usedFraction)
        XCTAssertEqual(headline.summary(showingRemaining: true), L10n.t("No reading"))
        XCTAssertEqual(snapshot.weeklyID, "gemini-weekly")
        let weekly = try XCTUnwrap(snapshot.windows.first { $0.id == "gemini-weekly" })
        XCTAssertEqual(weekly.usedFraction ?? -1, 0.6, accuracy: 1e-9)
    }

    func testAChosenWeeklyLimitWithNoValueReadsNothingUnderItsName() async throws {
        choose(.weekly)
        try write("""
        {"observedAt":"\(stamp(Date()))","gemini":{
          "fiveHour":{"remainingFraction":0.7,"resetsAt":"\(stamp(Date().addingTimeInterval(3600)))"},
          "weekly":{"remainingFraction":0.9,"resetsAt":"\(stamp(Date().addingTimeInterval(-60)))"}}}
        """)
        let snapshot = try await provider(bridge: BridgeCalls()).fetchSnapshot()

        let headline = try XCTUnwrap(snapshot.headline)
        XCTAssertEqual(headline.id, "gemini-weekly", "a weekly window past its reset is no value")
        XCTAssertEqual(headline.label, L10n.t("Weekly Limit"))
        XCTAssertNil(headline.usedFraction)
        XCTAssertEqual(snapshot.windows.first { $0.id == "gemini-hourly" }?.usedFraction ?? -1, 0.3,
                       accuracy: 1e-9)
    }

    /// Both windows missing under a chosen limit: still that limit's name,
    /// not the family-wide placeholder.
    func testAChosenLimitWithAnEmptyFileStillNamesTheLimit() async throws {
        choose(.fiveHour)
        try write(#"{"observedAt":"\#(stamp(Date()))","gemini":{}}"#)
        let snapshot = try await provider(bridge: BridgeCalls()).fetchSnapshot()
        XCTAssertEqual(snapshot.headlineID, "gemini-hourly")
        XCTAssertNil(snapshot.headline?.usedFraction)
        XCTAssertNil(snapshot.weeklyID)
    }

    /// A value of zero left is a value: the chosen window shows it spent.
    func testAChosenLimitAtZeroIsShownSpent() async throws {
        choose(.weekly)
        try write(onlyWeekly(fraction: 0))
        let snapshot = try await provider(bridge: BridgeCalls()).fetchSnapshot()
        XCTAssertEqual(snapshot.headlineID, "gemini-weekly")
        XCTAssertEqual(snapshot.headline?.usedFraction, 1)
    }

    /// Automatic is unchanged: it picks among what is there.
    func testAutomaticStillPicksWhatIsThere() async throws {
        try write(onlyWeekly())
        let snapshot = try await provider(bridge: BridgeCalls()).fetchSnapshot()
        XCTAssertEqual(snapshot.windows.map(\.id), ["gemini-weekly"])
        XCTAssertEqual(snapshot.headlineID, "gemini-weekly")
    }

    /// The file is the default profile's AGY. Another profile has its own
    /// login and must not be shown the default one's numbers.
    func testAnotherProfileDoesNotReadTheFile() throws {
        try write(freshFile())
        let work = AntigravityProfile(slug: "work", configDirectory: directory)
        let other = AntigravityProvider(profile: work, statusLineQuotaURL: file)
        XCTAssertNil(other.statusLineQuotaURL)
    }

    /// The settings row: connected through AGY, with no login read for it.
    func testTheAccountIsAGYsWhenTheFileIsThere() throws {
        let bridge = BridgeCalls()
        let absent = provider(bridge: bridge)
        try write(freshFile())
        XCTAssertEqual(absent.account()?.source, "AGY")
        XCTAssertNil(absent.account()?.manageURL)
    }

    /// No usable file: no account, and the row points at AGY's data — no app
    /// to open, no login, no button.
    func testWithoutAUsableFileTheRowGuidesToAGYsData() throws {
        let routed = provider(bridge: BridgeCalls())
        XCTAssertNil(routed.account())
        XCTAssertEqual(routed.signInRoute, .guidance(L10n.t(
            "Gemini is read from the file AGY's status line saves, and there is none yet. Set up AGY's status line and use AGY once.")))
        XCTAssertNil(routed.signInRoute.actionTitle)

        try write("{ not json")
        XCTAssertNil(routed.account())
        XCTAssertEqual(routed.signInRoute, .guidance(L10n.t(
            "The file AGY's status line saves cannot be read. Use AGY once and it is written again.")))
    }

    /// The third-party family keeps the route it always had.
    func testAThirdPartyReaderKeepsItsOwnRoute() throws {
        choose(.thirdParty)
        try write(freshFile())
        let routed = provider(bridge: BridgeCalls())
        XCTAssertFalse(routed.readsStatusLine)
        XCTAssertTrue(routed.keepsLastReading)
        XCTAssertEqual(routed.signInRoute, AntigravityProfile.default().signInRoute)
        XCTAssertNotEqual(routed.account()?.source, "AGY")
    }

    // MARK: - In the store

    private func isolatedArchive() -> UsageArchive {
        let name = "AntigravityStatusLineFetchTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return UsageArchive(defaults: defaults)
    }

    @MainActor
    private func cell(_ store: UsageStore, _ id: String) -> ProviderSnapshot? {
        store.snapshots.first { $0.id == id }
    }

    /// The reading is shown as of AGY's own time, and nothing is kept that a
    /// relaunch would restamp with Codenotch's.
    @MainActor
    func testTheStoreShowsTheFilesTimeAndKeepsNothing() async throws {
        let observed = ISO8601DateFormatter().date(from: stamp(Date().addingTimeInterval(-3600)))!
        try write(freshFile(observedAgo: 3600))
        let routed = provider(bridge: BridgeCalls())
        let archive = isolatedArchive()
        let store = UsageStore(providers: [routed], archive: archive)
        await store.refresh()

        let shown = try XCTUnwrap(cell(store, routed.id))
        XCTAssertEqual(shown.status, .stale(since: observed))
        XCTAssertEqual(shown.windows.map(\.id), ["gemini-hourly", "gemini-weekly"])
        XCTAssertNil(archive.load()[routed.id])

        let relaunched = UsageStore(providers: [routed], archive: archive)
        XCTAssertEqual(cell(relaunched, routed.id)?.windows, [], "a relaunch restored a reading")
    }

    /// A reading from a source this no longer reads is not restored on launch,
    /// and a file that cannot be used does not bring it back.
    @MainActor
    func testAnEarlierSourcesReadingIsNotRestored() async throws {
        try write("{ not json")
        let routed = provider(bridge: BridgeCalls())
        let archive = isolatedArchive()
        let earlier = ProviderSnapshot(id: routed.id, displayName: routed.displayName, glyph: .antigravity,
                                       fidelity: .official, status: .ok,
                                       windows: [LimitWindow(id: "gemini-hourly", label: "5-hour", usedFraction: 0.5,
                                                             resetsAt: Date().addingTimeInterval(3600))],
                                       headlineID: "gemini-hourly")
        archive.save([routed.id: (earlier, Date())])

        let store = UsageStore(providers: [routed], archive: archive)
        XCTAssertEqual(cell(store, routed.id)?.windows, [], "launch restored the earlier source")
        await store.refresh()

        let shown = try XCTUnwrap(cell(store, routed.id))
        XCTAssertEqual(shown.windows, [])
        XCTAssertEqual(shown.status, .unsupported(brokenText))
        XCTAssertNil(archive.load()[routed.id])
    }

    /// A good reading, then the file breaks or goes: no reading, not the last
    /// good one dimmed.
    @MainActor
    func testAFileThatBreaksAfterAReadingShowsNoReading() async throws {
        try write(freshFile())
        let routed = provider(bridge: BridgeCalls())
        let store = UsageStore(providers: [routed], archive: isolatedArchive())
        await store.refresh()
        XCTAssertEqual(cell(store, routed.id)?.windows.count, 2)

        try write("{ not json")
        await store.refresh()
        XCTAssertEqual(cell(store, routed.id)?.windows, [])
        XCTAssertEqual(cell(store, routed.id)?.status, .unsupported(brokenText))

        try FileManager.default.removeItem(at: file)
        await store.refresh()
        XCTAssertEqual(cell(store, routed.id)?.windows, [])
        XCTAssertEqual(cell(store, routed.id)?.status, .unsupported(missingText))
    }

    /// Changing family moves between the file and the other sources. The
    /// numbers on screen go at once and the new source is read straight away;
    /// neither source's figure is shown under the other.
    @MainActor
    func testSwitchingFamilyShowsTheNewSourceAtOnce() async throws {
        try write(freshFile())
        let bridge = BridgeCalls()
        let thirdParty = [LimitWindow(id: "3p-weekly", label: "Weekly", usedFraction: 0.3, duration: 7 * 86400)]
        let routed = provider(bridge: bridge, answer: thirdParty)
        let archive = isolatedArchive()
        let store = UsageStore(providers: [routed], archive: archive)
        await store.refresh()
        XCTAssertEqual(cell(store, routed.id)?.windows.map(\.id), ["gemini-hourly", "gemini-weekly"])

        choose(.thirdParty)
        store.reevaluate(providerID: routed.id)
        XCTAssertFalse(store.snapshots.contains { $0.id == routed.id && !$0.windows.isEmpty },
                       "the file's numbers stayed up under the third-party choice")
        await store.refresh(providerID: routed.id)?.value
        XCTAssertEqual(cell(store, routed.id)?.windows.map(\.id), ["3p-weekly"])
        XCTAssertEqual(bridge.count, 1)

        // Within the third-party source, a limit change re-resolves in place,
        // as before.
        choose(.weekly)
        store.reevaluate(providerID: routed.id)
        XCTAssertEqual(cell(store, routed.id)?.windows.map(\.id), ["3p-weekly"])

        choose(.gemini)
        choose(.automatic)
        store.reevaluate(providerID: routed.id)
        XCTAssertFalse(store.snapshots.contains { $0.id == routed.id && !$0.windows.isEmpty },
                       "the third-party numbers stayed up under the Gemini choice")
        await store.refresh(providerID: routed.id)?.value
        XCTAssertEqual(cell(store, routed.id)?.windows.map(\.id), ["gemini-hourly", "gemini-weekly"])
        XCTAssertNil(archive.load()[routed.id], "the third-party reading was kept")
        XCTAssertEqual(bridge.count, 1, "the language server was asked on the file's route")
    }

    /// On the file's route a chosen limit is read again, so its "no reading"
    /// appears without waiting for the next poll.
    @MainActor
    func testChoosingALimitOnTheFilesRouteReadsAgain() async throws {
        try write(onlyWeekly())
        let routed = provider(bridge: BridgeCalls())
        let store = UsageStore(providers: [routed], archive: isolatedArchive())
        await store.refresh()
        XCTAssertEqual(cell(store, routed.id)?.headlineID, "gemini-weekly")

        choose(.fiveHour)
        store.reevaluate(providerID: routed.id)
        await store.refresh(providerID: routed.id)?.value
        XCTAssertEqual(cell(store, routed.id)?.headlineID, "gemini-hourly")
        XCTAssertNil(cell(store, routed.id)?.headline?.usedFraction)
    }

    // MARK: - Drawn on the notch

    private func onlyFiveHour() -> String {
        """
        {"observedAt":"\(stamp(Date()))","gemini":{
          "fiveHour":{"remainingFraction":0.7,"resetsAt":"\(stamp(Date().addingTimeInterval(3600)))"}}}
        """
    }

    @MainActor
    private func drawnCell(_ store: UsageStore, _ id: String) -> ProviderSnapshot? {
        AppDelegate.drawn(store.snapshots, weekly: true, paced: true, fullest: true)
            .first { $0.id == id }
    }

    /// A limit chosen in Settings is what the ring draws, with the app's
    /// weekly-first switched on, whether the file has a value for it or not.
    /// Automatic still gives way to weekly-first, as every source does.
    @MainActor
    func testWeeklyFirstDoesNotTakeAChosenLimitsRing() async throws {
        let routed = provider(bridge: BridgeCalls())
        let store = UsageStore(providers: [routed], archive: isolatedArchive())
        let cases: [(AntigravityHeadlineLimit, String, String, Bool)] = [
            (.fiveHour, freshFile(), "gemini-hourly", true),
            (.fiveHour, onlyWeekly(), "gemini-hourly", false),
            (.weekly, freshFile(), "gemini-weekly", true),
            (.weekly, onlyFiveHour(), "gemini-weekly", false),
        ]
        for (limit, json, expected, hasValue) in cases {
            choose(limit)
            try write(json)
            await store.refresh(providerID: routed.id)?.value
            let drawn = try XCTUnwrap(drawnCell(store, routed.id))
            XCTAssertEqual(drawn.headlineID, expected, "\(limit), value: \(hasValue)")
            XCTAssertEqual(drawn.headline?.usedFraction != nil, hasValue, "\(limit), value: \(hasValue)")
        }

        choose(.automatic)
        try write(freshFile())
        await store.refresh(providerID: routed.id)?.value
        XCTAssertEqual(cell(store, routed.id)?.headlineID, "gemini-hourly")
        XCTAssertEqual(drawnCell(store, routed.id)?.headlineID, "gemini-weekly",
                       "Automatic no longer gave way to weekly-first")
    }

    // MARK: - Overtaken by a change in Settings

    private func probeKeychain() -> BridgeCalls {
        let reads = BridgeCalls()
        AntigravityCredentials.readKeychainForTesting = { _ in reads.called(); return (errSecItemNotFound, nil) }
        addTeardownBlock { AntigravityCredentials.readKeychainForTesting = nil }
        return reads
    }

    private var thirdPartyAnswer: [LimitWindow] {
        [LimitWindow(id: "3p-weekly", label: "Weekly", usedFraction: 0.3, duration: 7 * 86400)]
    }

    private func gatedProvider(_ gate: BridgeGate) -> AntigravityProvider {
        AntigravityProvider(session: CountingStub.session(),
                            localQuota: { await gate.ask() },
                            statusLineQuotaURL: file)
    }

    /// Claude and GPT chosen, the language server still answering, and Gemini
    /// chosen meanwhile: whatever the server then says, the fetch stops there.
    /// It reads no keychain and asks nothing of Google under the new choice.
    private func expectStopsWhenGeminiIsChosenMidFetch(answer: [LimitWindow]?,
                                                       line: UInt = #line) async throws {
        try write(freshFile())
        choose(.thirdParty)
        let keychain = probeKeychain()
        let gate = BridgeGate()
        let routed = gatedProvider(gate)
        let fetch = Task { try await routed.fetchSnapshot() }
        await gate.untilAsked()
        choose(.gemini)
        gate.answer(answer)

        switch await fetch.result {
        case .success(let snapshot):
            XCTFail("an overtaken fetch returned \(snapshot.windows.map(\.id))", line: line)
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "\(error)", line: line)
        }
        XCTAssertEqual(CountingStub.requestCount, 0, "Google was asked", line: line)
        XCTAssertEqual(keychain.count, 0, "the keychain was read", line: line)
    }

    func testAnAnswerAfterGeminiIsChosenGoesNoFurther() async throws {
        try await expectStopsWhenGeminiIsChosenMidFetch(answer: thirdPartyAnswer)
    }

    func testNoAnswerAfterGeminiIsChosenGoesNoFurther() async throws {
        try await expectStopsWhenGeminiIsChosenMidFetch(answer: nil)
    }

    /// The same, through the store: the switch cancels the old fetch, the file
    /// is read at once, and the old fetch neither shows its answer nor goes on.
    @MainActor
    func testAFetchOvertakenInTheStoreLeavesOnlyTheFile() async throws {
        try write(freshFile())
        choose(.thirdParty)
        let keychain = probeKeychain()
        let gate = BridgeGate()
        let routed = gatedProvider(gate)
        let store = UsageStore(providers: [routed], archive: isolatedArchive())
        let old = store.refresh(providerID: routed.id)
        await gate.untilAsked()

        choose(.gemini)
        store.reevaluate(providerID: routed.id)
        await store.settleForTesting()
        gate.answer(thirdPartyAnswer)
        await old?.value
        await store.settleForTesting()

        XCTAssertEqual(cell(store, routed.id)?.windows.map(\.id), ["gemini-hourly", "gemini-weekly"])
        XCTAssertEqual(CountingStub.requestCount, 0, "Google was asked")
        XCTAssertEqual(keychain.count, 0, "the keychain was read")
    }

    // MARK: - The settings row while it is open

    @MainActor
    private func row(_ store: UsageStore, _ id: String) -> ProviderSummary? {
        store.providerSummaries.first { $0.id == id }
    }

    /// The file appearing, breaking or going is seen by the ordinary reads, and
    /// Settings is told to re-read its rows then — and only then.
    @MainActor
    func testTheSettingsRowFollowsTheFileOnlyWhenItChanges() async throws {
        try write(freshFile())
        let routed = provider(bridge: BridgeCalls())
        let store = UsageStore(providers: [routed], archive: isolatedArchive())
        await store.refresh()
        var revision = store.providerAccountRevision
        XCTAssertEqual(row(store, routed.id)?.account?.source, "AGY")

        try write(freshFile(observedAgo: 30))
        await store.refresh()
        XCTAssertEqual(store.providerAccountRevision, revision, "a new figure re-read the rows")

        try write("{ not json")
        await store.refresh()
        XCTAssertEqual(store.providerAccountRevision, revision + 1)
        XCTAssertNil(row(store, routed.id)?.account)
        XCTAssertEqual(row(store, routed.id)?.signIn, .guidance(L10n.t(
            "The file AGY's status line saves cannot be read. Use AGY once and it is written again.")))
        revision = store.providerAccountRevision

        await store.refresh()
        XCTAssertEqual(store.providerAccountRevision, revision, "an unchanged state re-read the rows")

        try FileManager.default.removeItem(at: file)
        await store.refresh()
        XCTAssertEqual(store.providerAccountRevision, revision + 1)
        XCTAssertEqual(row(store, routed.id)?.signIn, .guidance(L10n.t(
            "Gemini is read from the file AGY's status line saves, and there is none yet. Set up AGY's status line and use AGY once.")))
        revision = store.providerAccountRevision

        try write(freshFile())
        await store.refresh()
        XCTAssertEqual(store.providerAccountRevision, revision + 1)
        XCTAssertEqual(row(store, routed.id)?.account?.source, "AGY")
    }
}

/// A language server that answers only when told, so a test can change the
/// choice in Settings while a fetch is waiting on it.
private final class BridgeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: CheckedContinuation<[LimitWindow]?, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func ask() async -> [LimitWindow]? {
        await withCheckedContinuation { continuation in
            lock.lock()
            reply = continuation
            let waiter = waiting
            waiting = nil
            lock.unlock()
            waiter?.resume()
        }
    }

    func untilAsked() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if reply != nil {
                lock.unlock()
                continuation.resume()
                return
            }
            waiting = continuation
            lock.unlock()
        }
    }

    func answer(_ windows: [LimitWindow]?) {
        lock.lock()
        let pending = reply
        reply = nil
        lock.unlock()
        pending?.resume(returning: windows)
    }
}

private final class BridgeCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func called() { lock.lock(); calls += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
}

/// Counts every request and answers 403, so a request that should not have
/// been made ends without a network round trip.
private final class CountingStub: URLProtocol {
    private static let lock = NSLock()
    private static var served = 0

    static func reset() { lock.lock(); served = 0; lock.unlock() }

    static var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountingStub.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock(); Self.served += 1; Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 403,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class AntigravityUsageCLITests: XCTestCase {
    private let sampleOutput = Data("""
    {
      "status": "SUCCESS",
      "command": {
        "name": "usage",
        "data": {
          "groups": [
            {
              "name": "Gemini Models",
              "buckets": [
                {
                  "id": "gemini-weekly",
                  "window": "weekly",
                  "remaining_fraction": 0.68,
                  "reset_time": "2026-12-08T21:23:42Z"
                },
                {
                  "id": "gemini-5h",
                  "window": "5h",
                  "remaining_fraction": 0.76,
                  "reset_time": "2026-12-03T11:13:41Z"
                }
              ]
            },
            {
              "name": "Claude and GPT models",
              "buckets": [
                {
                  "id": "3p-weekly",
                  "window": "weekly",
                  "remaining_fraction": 1,
                  "reset_time": "1970-01-01T00:00:00Z"
                },
                {
                  "id": "3p-5h",
                  "window": "5h",
                  "remaining_fraction": 1,
                  "reset_time": "1970-01-01T00:00:00Z"
                }
              ]
            }
          ]
        }
      }
    }
    """.utf8)

    func testParsesGeminiAndThirdPartyBucketsAndClearsEpochResets() throws {
        let now = ISO8601DateFormatter().date(from: "2026-12-03T10:00:00Z")!
        let windows = try AntigravityUsageCLI.parse(sampleOutput, now: now)
        XCTAssertEqual(windows.map(\.id), ["gemini-hourly", "gemini-weekly", "3p-hourly", "3p-weekly"])
        XCTAssertEqual(windows[0].usedFraction ?? -1, 0.24, accuracy: 0.0001)
        XCTAssertNotNil(windows[0].resetsAt)
        XCTAssertEqual(windows[1].usedFraction ?? -1, 0.32, accuracy: 0.0001)
        XCTAssertEqual(windows[2].usedFraction ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertNil(windows[2].resetsAt)
    }

    func testOfficialCLICachesStandardAndLiveReadsAndRefetchesOnFromSource() async throws {
        let counter = BridgeCalls()
        let payload = sampleOutput
        let provider = AntigravityProvider(
            cliUsage: {
                counter.called()
                return payload
            }
        )
        XCTAssertTrue(provider.usesOfficialCLI)
        XCTAssertEqual(provider.account()?.plan, "Official CLI")

        let first = try await provider.fetchSnapshot(freshness: .standard)
        XCTAssertEqual(first.status, ProviderStatus.ok)
        XCTAssertEqual(counter.count, 1)

        // Within throttle windows, .standard and .live reuse the cached reading.
        _ = try await provider.fetchSnapshot(freshness: .standard)
        _ = try await provider.fetchSnapshot(freshness: .live)
        XCTAssertEqual(counter.count, 1)

        // Manual refresh (.fromSource) always queries the CLI again.
        _ = try await provider.fetchSnapshot(freshness: .fromSource)
        XCTAssertEqual(counter.count, 2)
    }
}
