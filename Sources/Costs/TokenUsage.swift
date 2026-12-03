import Foundation
import SQLite3

extension CostStore {
    /// The per-day token chart and summary for a Claude login, from the
    /// indexed turns: the same shape the Codex server publishes, so the card
    /// draws both alike. Nil until anything has been indexed.
    func tokenUsage(now: Date = Date(), calendar: Calendar = .current) -> CodexTokenUsage? {
        let dayOrdinal = Int(calendar.startOfDay(for: now).timeIntervalSince1970)
        let tzSeconds = calendar.timeZone.secondsFromGMT(for: now)
        var days: [(key: String, tokens: Int)] = []
        var lifetime = 0
        var cacheHit: (hit: Bool, value: CodexTokenUsage?) = (false, nil)
        var snapshotGen: UInt64 = 0
        queue.sync {
            snapshotGen = eventsGeneration
            if let key = cachedTokenUsageKey,
               key.generation == eventsGeneration,
               key.day == dayOrdinal,
               key.tzSeconds == tzSeconds {
                cacheHit = (true, cachedTokenUsageValue)
                return
            }
            let sql = "SELECT date(ts, 'unixepoch', 'localtime') AS d, SUM(input + output + cache_read + cache_write)"
                    + " FROM usage_event GROUP BY d ORDER BY d"
            guard let st = prepare(sql) else { return }
            defer { sqlite3_finalize(st) }
            while sqlite3_step(st) == SQLITE_ROW {
                let key = text(st, 0) ?? ""
                let tokens = Int(sqlite3_column_int64(st, 1))
                days.append((key, tokens))
                lifetime += tokens
            }
        }
        if cacheHit.hit { return cacheHit.value }
        guard !days.isEmpty else {
            queue.sync {
                if eventsGeneration == snapshotGen {
                    cachedTokenUsageKey = (snapshotGen, dayOrdinal, tzSeconds)
                    cachedTokenUsageValue = nil
                }
            }
            return nil
        }

        // Streaks over calendar days with any usage. SQLite wrote the keys as
        // Gregorian dates, so read them back in Gregorian: on a Buddhist or
        // Japanese system calendar "2026" would otherwise parse as another
        // century and today would never match the newest day.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let formatter = DateFormatter()
        formatter.calendar = gregorian
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let dates = days.compactMap { formatter.date(from: $0.key) }.map { calendar.startOfDay(for: $0) }
        var longest = 0, run = 0
        var previous: Date?
        for d in dates {
            if let p = previous, let next = calendar.date(byAdding: .day, value: 1, to: p), calendar.isDate(next, inSameDayAs: d) {
                run += 1
            } else {
                run = 1
            }
            longest = max(longest, run)
            previous = d
        }
        var current = 0
        if let last = dates.last {
            let today = calendar.startOfDay(for: now)
            let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
            if calendar.isDate(last, inSameDayAs: today) || calendar.isDate(last, inSameDayAs: yesterday) { current = run }
        }

        let summary = CodexTokenUsage.Summary(lifetimeTokens: lifetime,
                                              peakDailyTokens: days.map(\.tokens).max(),
                                              longestRunningTurnSeconds: nil,
                                              currentStreakDays: current,
                                              longestStreakDays: longest)
        let buckets = days.map { CodexTokenUsage.DailyBucket(startDate: $0.key, tokens: $0.tokens) }
        let result = CodexTokenUsage(summary: summary, dailyUsageBuckets: buckets)
        queue.sync {
            if eventsGeneration == snapshotGen {
                cachedTokenUsageKey = (snapshotGen, dayOrdinal, tzSeconds)
                cachedTokenUsageValue = result
            }
        }
        return result
    }
}
