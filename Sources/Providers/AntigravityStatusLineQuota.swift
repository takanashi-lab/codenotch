import Foundation

/// Gemini's quota as the Antigravity CLI's own `statusLine` reported it.
///
/// AGY hands its status-line command the same figures `/usage` shows. A
/// status-line script on this Mac saves the Gemini part of that to
/// `Application Support/Codenotch/antigravity-quota.json`:
///
///     {"observedAt": "2026-12-02T14:51:20Z",
///      "gemini": {"fiveHour": {"remainingFraction": 0.82, "resetsAt": "…"},
///                 "weekly":   {"remainingFraction": 0.89, "resetsAt": "…"}}}
///
/// Reading it needs no credential and no request to Google: AGY signed in and
/// asked, and the file is what it was told. That is the point of it. Every
/// other source either borrows Antigravity's token or calls Cloud Code's
/// internal endpoints, and both broke on current AGY releases
/// (vinzdg/codenotch#597).
///
/// Only the `gemini` object is read. Another family in the same file is a
/// different allowance, and showing it here would put its number on the
/// Gemini ring.
enum AntigravityStatusLineQuota {
    /// What the file said, after everything that cannot be shown as a current
    /// reading has been left out.
    struct Reading: Equatable {
        let observedAt: Date
        let windows: [LimitWindow]
    }

    /// Why a file that exists could not be used at all.
    enum Failure: Error, Equatable {
        case unreadable
        case malformed
    }

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Codenotch", isDirectory: true)
            .appendingPathComponent("antigravity-quota.json")
    }

    /// How old a reading may be before it is shown as stale. The status line
    /// is redrawn while AGY is in use, so a file that has not changed for a
    /// while is AGY being idle or closed — the numbers are still the last ones
    /// it saw, and the ring says how old they are rather than passing them off
    /// as current.
    static let freshness: TimeInterval = 10 * 60

    /// Clock skew tolerated before an `observedAt` in the future is refused.
    /// A reading from tomorrow is not a reading, and would never go stale.
    static let futureTolerance: TimeInterval = 5 * 60

    /// Nil when there is no file: AGY's status line has not saved one. A file
    /// that exists and cannot be used throws. The caller reports either as no
    /// reading rather than asking a source that needs the token this exists
    /// to avoid.
    static func read(at url: URL, now: Date = Date()) throws -> Reading? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { throw Failure.unreadable }
        return try parse(data, now: now)
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> Reading {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let observedAt = date(root["observedAt"]),
              observedAt.timeIntervalSince(now) <= futureTolerance
        else { throw Failure.malformed }

        // No `gemini` object is a file that has nothing for this family, not a
        // broken one: the reading is empty, and the ring says so.
        let gemini = root["gemini"] as? [String: Any] ?? [:]
        let age = max(0, now.timeIntervalSince(observedAt))
        let windows = [
            window(gemini["fiveHour"], slot: .fiveHour, age: age, now: now),
            window(gemini["weekly"], slot: .weekly, age: age, now: now),
        ].compactMap { $0 }
        return Reading(observedAt: observedAt, windows: windows)
    }

    /// The file's two windows, named once so that a window reading nothing
    /// carries exactly the id, label and length a reading would.
    enum Slot {
        case fiveHour, weekly

        var id: String { self == .fiveHour ? "gemini-hourly" : "gemini-weekly" }
        var label: String { self == .fiveHour ? L10n.t("5-hour Limit") : L10n.t("Weekly Limit") }
        var duration: TimeInterval { self == .fiveHour ? 5 * 3600 : 7 * 86400 }
    }

    /// The window the chosen limit names, reading nothing, when the reading
    /// has no current value for it. Nil for Automatic, which picks among what
    /// is there, and when the chosen window is present.
    static func noReading(for limit: AntigravityHeadlineLimit, in windows: [LimitWindow]) -> LimitWindow? {
        let slot: Slot
        switch limit {
        case .automatic: return nil
        case .fiveHour: slot = .fiveHour
        case .weekly: slot = .weekly
        }
        guard !windows.contains(where: { $0.id == slot.id }) else { return nil }
        return LimitWindow(id: slot.id, group: L10n.t("Gemini Models"), label: slot.label,
                           usedFraction: nil, duration: slot.duration)
    }

    /// One window, or nil when it cannot be shown as the current reading.
    ///
    /// Left out:
    /// - a missing or invalid `remainingFraction`. Zero is kept: it is a spent
    ///   allowance, the one reading that must not turn into a blank;
    /// - a window whose reset time has passed since AGY saw it, because the
    ///   number it carries belongs to the period that just ended;
    /// - a window with no reset time that is older than its own length, for
    ///   the same reason, when nothing says when that happened.
    ///
    /// A reset time that is present but unreadable is treated as absent: the
    /// remaining fraction is still what AGY reported.
    private static func window(_ value: Any?, slot: Slot, age: TimeInterval, now: Date) -> LimitWindow? {
        guard let object = value as? [String: Any],
              let remaining = fraction(object["remainingFraction"])
        else { return nil }
        let resetsAt = date(object["resetsAt"])
        if let resetsAt, resetsAt <= now { return nil }
        if resetsAt == nil, age >= slot.duration { return nil }
        return LimitWindow(id: slot.id,
                           group: L10n.t("Gemini Models"),
                           label: slot.label,
                           usedFraction: 1 - remaining,
                           resetsAt: resetsAt,
                           duration: slot.duration)
    }

    /// A number in 0...1. JSON `true` decodes as an `NSNumber` too, and is not
    /// a fraction.
    private static func fraction(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let fraction = number.doubleValue
        guard fraction.isFinite, (0...1).contains(fraction) else { return nil }
        return fraction
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}

/// Reads Antigravity account quota through the official `agy usage --json`
/// subcommand (added in Antigravity CLI 1.5.22).
///
/// Running `agy usage --json` requires no Keychain scraping, no internal
/// Cloud Code PA requests, and no background `screen` daemon: the official
/// CLI authenticates itself and prints the same quota buckets shown by `/usage`.
enum AntigravityUsageCLI {
    enum Failure: Error, Equatable {
        case notInstalled
        case needsSignIn
        case unsupportedSubcommand
        case timedOut
        case malformed
        case failed(Int32)
    }

    struct Reading: Equatable {
        let fetchedAt: Date
        let windows: [LimitWindow]
    }

    /// Standard idle cache window (10 minutes) and active/live cache window
    /// (5 minutes, matching T3 Code PR #47750's `USAGE_REFRESH_INTERVAL_MS`).
    /// Each `agy` launch unpacks its runtime, so frequent polling is avoided.
    static let standardThrottle: TimeInterval = 10 * 60
    static let liveThrottle: TimeInterval = 5 * 60
    static let freshness: TimeInterval = 15 * 60

    static func locate(
        fileManager: FileManager = .default,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> URL? {
        var candidates: [URL] = [
            home.appendingPathComponent(".local/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
        ]
        if let pathEnv {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("agy"))
            }
        }
        var seen: Set<String> = []
        for url in candidates {
            let path = url.path
            guard seen.insert(path).inserted else { continue }
            if fileManager.isExecutableFile(atPath: path) {
                return url
            }
        }
        return nil
    }

    static func run(executable: URL, timeout: TimeInterval = 30) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = ["usage", "--json"]
                    process.standardInput = FileHandle.nullDevice
                    var env = ProcessInfo.processInfo.environment
                    let extraPaths = [
                        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
                        "/opt/homebrew/bin",
                        "/usr/local/bin",
                        "/usr/bin",
                        "/bin",
                    ]
                    let existing = env["PATH"] ?? ""
                    env["PATH"] = (extraPaths + [existing]).filter { !$0.isEmpty }.joined(separator: ":")
                    process.environment = env

                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    process.standardOutput = outPipe
                    process.standardError = errPipe

                    let lock = NSLock()
                    var finished = false
                    var timedOut = false
                    var stdoutData = Data()
                    var stderrData = Data()

                    let finishOnce: (Swift.Result<Data, Error>) -> Void = { result in
                        lock.lock()
                        guard !finished else {
                            lock.unlock()
                            return
                        }
                        finished = true
                        lock.unlock()
                        continuation.resume(with: result)
                    }

                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timer.schedule(deadline: .now() + timeout)
                    timer.setEventHandler {
                        lock.lock()
                        guard !finished else {
                            lock.unlock()
                            return
                        }
                        timedOut = true
                        lock.unlock()
                        if process.isRunning { process.terminate() }
                        finishOnce(.failure(Failure.timedOut))
                    }

                    do {
                        try process.run()
                    } catch {
                        timer.cancel()
                        finishOnce(.failure(Failure.notInstalled))
                        return
                    }
                    timer.resume()

                    let readGroup = DispatchGroup()
                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        readGroup.leave()
                    }
                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        readGroup.leave()
                    }

                    process.waitUntilExit()
                    readGroup.wait()
                    timer.cancel()

                    lock.lock()
                    let wasTimedOut = timedOut
                    lock.unlock()
                    if wasTimedOut { return }

                    let status = process.terminationStatus
                    if status == 0 {
                        finishOnce(.success(stdoutData))
                        return
                    }
                    let stderrText = String(data: stderrData, encoding: .utf8) ?? ""
                    let lower = stderrText.lowercased()
                    if lower.contains("please sign in") || lower.contains("not signed in") {
                        finishOnce(.failure(Failure.needsSignIn))
                    } else if lower.contains("unexpected argument \"usage\"") || lower.contains("unknown command") {
                        finishOnce(.failure(Failure.unsupportedSubcommand))
                    } else {
                        finishOnce(.failure(Failure.failed(status)))
                    }
                }
            }
        } onCancel: {
            // Cancellation unwinds when the child exits or hits timeout.
        }
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> [LimitWindow] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]]
        else {
            throw Failure.malformed
        }

        var byID: [String: LimitWindow] = [:]
        for group in groups {
            let groupName = (group["name"] as? String ?? "").lowercased()
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for bucket in buckets {
                if bucket["disabled"] as? Bool == true { continue }
                guard let idRaw = bucket["id"] as? String,
                      let remaining = fraction(bucket["remaining_fraction"])
                else { continue }

                let lowerID = idRaw.lowercased()
                let windowKind = (bucket["window"] as? String ?? "").lowercased()
                let isGemini = lowerID.hasPrefix("gemini") || groupName.contains("gemini")
                let isThirdParty = lowerID.hasPrefix("3p") || groupName.contains("claude") || groupName.contains("gpt")
                guard isGemini || isThirdParty else { continue }

                let isWeekly = windowKind == "weekly" || lowerID.contains("weekly")
                let isFiveHour = windowKind == "5h" || lowerID.contains("5h") || lowerID.contains("hourly")
                guard isWeekly || isFiveHour else { continue }

                let canonicalID = isGemini
                    ? (isWeekly ? "gemini-weekly" : "gemini-hourly")
                    : (isWeekly ? "3p-weekly" : "3p-hourly")
                let resetsAt = validResetDate(bucket["reset_time"])
                if let resetsAt, resetsAt <= now { continue }

                let window = LimitWindow(
                    id: canonicalID,
                    group: isGemini ? L10n.t("Gemini Models") : L10n.t("Claude and GPT models"),
                    label: isWeekly ? L10n.t("Weekly Limit") : L10n.t("5-hour Limit"),
                    usedFraction: 1 - remaining,
                    resetsAt: resetsAt,
                    duration: isWeekly ? 7 * 86400 : 5 * 3600
                )
                if let existing = byID[canonicalID] {
                    if (window.usedFraction ?? 0) > (existing.usedFraction ?? 0) {
                        byID[canonicalID] = window
                    }
                } else {
                    byID[canonicalID] = window
                }
            }
        }

        return ["gemini-hourly", "gemini-weekly", "3p-hourly", "3p-weekly"].compactMap { byID[$0] }
    }

    private static func fraction(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let value = number.doubleValue
        guard value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    private static func validResetDate(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        let plain = ISO8601DateFormatter()
        let parsed: Date?
        if let date = plain.date(from: text) {
            parsed = date
        } else {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            parsed = fractional.date(from: text)
        }
        // Untouched buckets report the Unix epoch (1970-01-01T00:00:00Z).
        guard let parsed, parsed.timeIntervalSince1970 > 0 else { return nil }
        return parsed
    }
}
