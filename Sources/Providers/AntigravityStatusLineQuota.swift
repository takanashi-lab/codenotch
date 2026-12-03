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
