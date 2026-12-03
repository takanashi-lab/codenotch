import Combine
import Darwin
import Foundation
import SQLite3

/// Notices when Antigravity is working.
///
/// Its transcripts are appended to as an agent runs, so a file written moments
/// ago is a turn in progress. The step *statuses* cannot be used for this —
/// every one of them says `DONE`, because a step is only written once it is
/// finished. Recency is the signal there is.
///
/// Without this the Gemini ring never showed the working state that Claude,
/// Cursor and Codex all had, and the store never learned Antigravity was busy,
/// so it stayed on its slow idle poll while usage was actively being spent.
final class AntigravityActivityMonitor: AgentActivityMonitor {
    @Published private(set) var sessions: [AgentSession] = []
    var sessionsPublisher: AnyPublisher<[AgentSession], Never> { $sessions.eraseToAnyPublisher() }

    private let roots: [URL]
    private let interval: TimeInterval
    /// How recently a transcript must have been written to count as live.
    /// Generous, because a model can think for a while between two lines.
    private let staleAfter: TimeInterval
    private var timer: Timer?
    private let scanQueue = DispatchQueue(label: "com.vinz.codenotch.sessions.antigravity", qos: .utility)
    private let stateCache = StateCache()
    private var scanInFlight = false
    private var generation: UInt64 = 0

    /// Remembers the parsed `(state, waitingFor)` for the newest transcript +
    /// conversation database so idle polls do not re-read `transcript.jsonl`
    /// or open/close SQLite when neither file changed.
    final class StateCache {
        struct FileStamp: Equatable {
            let sec: Int
            let nsec: Int
            let size: Int64

            static func of(_ path: String) -> FileStamp? {
                var info = stat()
                guard stat(path, &info) == 0 else { return nil }
                return FileStamp(sec: info.st_mtimespec.tv_sec,
                                 nsec: info.st_mtimespec.tv_nsec,
                                 size: info.st_size)
            }
        }

        struct Key: Equatable {
            let transcriptPath: String
            let transcript: FileStamp?
            let db: FileStamp?
            let wal: FileStamp?
            let localeID: String
        }

        private var lastKey: Key?
        private var lastState: (state: AgentSession.State, waitingFor: String?)?

        func resolvedState(
            trajectory: URL,
            compute: () -> (state: AgentSession.State, waitingFor: String?)
        ) -> (state: AgentSession.State, waitingFor: String?) {
            let dbPath = AntigravityActivityMonitor.conversationDBURL(for: trajectory).path
            let key = Key(
                transcriptPath: trajectory.path,
                transcript: FileStamp.of(trajectory.path),
                db: FileStamp.of(dbPath),
                wal: FileStamp.of(dbPath + "-wal"),
                localeID: L10n.locale.identifier
            )
            if key == lastKey, let lastState {
                return lastState
            }
            let computed = compute()
            lastKey = key
            lastState = computed
            return computed
        }
    }

    init(roots: [URL] = AntigravityActivity.transcriptRoots,
         interval: TimeInterval = 2,
         staleAfter: TimeInterval = 45) {
        self.roots = roots
        self.interval = interval
        self.staleAfter = staleAfter
    }

    convenience init(profile: AntigravityProfile,
                     interval: TimeInterval = 2,
                     staleAfter: TimeInterval = 45) {
        let roots = profile.slug == nil ? AntigravityActivity.transcriptRoots : [profile.brainDirectory]
        self.init(roots: roots, interval: interval, staleAfter: staleAfter)
    }

    func start() {
        stop()
        pollSync()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.pollAsync()
        }
        timer.tolerance = min(0.3, interval * 0.25)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        generation &+= 1
    }

    private func pollSync() {
        let roots = self.roots
        let staleAfter = self.staleAfter
        let cache = self.stateCache
        let found = scanQueue.sync {
            Self.read(roots: roots, staleAfter: staleAfter, cache: cache)
        }
        guard found != sessions else { return }
        sessions = found
    }

    private func pollAsync() {
        guard !scanInFlight else { return }
        scanInFlight = true
        let expectedGeneration = generation
        let roots = self.roots
        let staleAfter = self.staleAfter
        let cache = self.stateCache
        scanQueue.async { [weak self] in
            let found = Self.read(roots: roots, staleAfter: staleAfter, cache: cache)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scanInFlight = false
                    guard self.generation == expectedGeneration else { return }
                    guard found != self.sessions else { return }
                    self.sessions = found
                }
            }
        }
    }

    /// The most recent turn across every install — the same reasoning as
    /// `AntigravityActivity.transcriptRoots`. Watching one directory meant the
    /// ring never span for anyone whose Antigravity wrote to another.
    static func read(roots: [URL], staleAfter: TimeInterval, now: Date = Date(),
                     cache: StateCache? = nil) -> [AgentSession] {
        roots
            .flatMap { read(root: $0, staleAfter: staleAfter, now: now, cache: cache) }
            .max { $0.since < $1.since }
            .map { [$0] } ?? []
    }

    static func read(root: URL, staleAfter: TimeInterval, now: Date = Date(),
                     cache: StateCache? = nil) -> [AgentSession] {
        let manager = FileManager.default
        guard let trajectories = try? manager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) else { return [] }

        var newest: (url: URL, modified: Date)?
        for trajectory in trajectories {
            // String path, not `appendingPathComponent`: that constructor
            // touches the filesystem per call, which is one syscall too many
            // in a loop over every conversation ever written, on every tick.
            // The same goes for `attributesOfItem`, which pulls every
            // extended attribute along with the date — `stat` is the one
            // syscall that answers this.
            let transcriptPath = trajectory.path
                + "/.system_generated/logs/transcript.jsonl"
            var info = stat()
            guard stat(transcriptPath, &info) == 0 else { continue }
            let modified = Date(timeIntervalSince1970:
                TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            if newest == nil || modified > newest!.modified {
                newest = (URL(fileURLWithPath: transcriptPath), modified)
            }
        }

        guard let newest, let session = session(trajectory: newest.url,
                                                modified: newest.modified,
                                                staleAfter: staleAfter, now: now,
                                                cache: cache)
        else { return [] }
        return [session]
    }

    static func tail(of url: URL, bytes: Int = 64 * 1024) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let start = end > UInt64(bytes) ? end - UInt64(bytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil else { return nil }
        return try? handle.readToEnd()
    }

    static func parseState(inTail data: Data) -> (state: AgentSession.State, waitingFor: String?) {
        let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        
        var isTurnOver = false
        
        for line in lines.reversed() {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = json["type"] as? String else { continue }
            
            if type == "USER_INPUT" {
                if isTurnOver {
                    return (.idle, nil)
                } else {
                    return (.busy, nil)
                }
            } else if type == "PLANNER_RESPONSE" {
                if let toolCalls = json["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                    for call in toolCalls {
                        guard let name = call["name"] as? String else { continue }
                        if name.contains("ask_question") {
                            return (.waiting, L10n.t("Question"))
                        }
                        if name.contains("multi_replace_file_content") || name.contains("write_to_file") || name.contains("replace_file_content") {
                            if let args = call["arguments"] as? [String: Any],
                               let meta = args["ArtifactMetadata"] as? [String: Any],
                               meta["RequestFeedback"] as? Bool == true {
                                return (.waiting, L10n.t("Approval"))
                            }
                        }
                    }
                    if !isTurnOver {
                        return (.busy, nil)
                    }
                } else {
                    isTurnOver = true
                }
            } else if type == "EPHEMERAL_MESSAGE" || type == "CONVERSATION_HISTORY" || type == "KNOWLEDGE_ARTIFACTS" || type == "CHECKPOINT" {
                continue
            } else {
                if !isTurnOver {
                    return (.busy, nil) // A tool response
                }
            }
        }
        
        return (.idle, nil)
    }

    nonisolated private static func conversationDBURL(for trajectory: URL) -> URL {
        let conversationID = trajectory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        return trajectory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("conversations/" + conversationID + ".db")
    }

    /// Only a transcript written within the window counts. An older one is a
    /// finished turn, and showing it as work in progress would be a guess
    /// dressed as a fact.
    static func session(
        trajectory: URL, modified: Date, staleAfter: TimeInterval, now: Date,
        cache: StateCache? = nil
    ) -> AgentSession? {
        let resolve = { () -> (state: AgentSession.State, waitingFor: String?) in
            var (state, waitingFor) = tail(of: trajectory).map(parseState(inTail:)) ?? (.idle, nil)
            if state == .busy {
                let dbURL = conversationDBURL(for: trajectory)
                if let db = SQLiteStore.open(dbURL) {
                    defer { sqlite3_close(db) }
                    // `status` is Antigravity's CortexStepStatus: 9 is WAITING,
                    // the step held for the person's approval. 2 is RUNNING, the
                    // newest step of every tool call in flight, and reading that
                    // as a wait peeked the notch once per tool in a busy turn.
                    let rows = SQLiteStore.rows(in: db, sql: "SELECT status FROM steps ORDER BY idx DESC LIMIT 1")
                    if rows.first == "9" {
                        state = .waiting
                        waitingFor = L10n.t("Permission")
                    }
                }
            }
            return (state, waitingFor)
        }
        var (state, waitingFor) = cache?.resolvedState(trajectory: trajectory, compute: resolve) ?? resolve()
        
        let age = now.timeIntervalSince(modified)
        
        if state == .idle {
            if age <= 9 {
                state = .success
            } else {
                return nil
            }
        } else if state == .busy {
            // Fallback timeout for busy state, just in case the file stops updating
            // due to a crash but the state didn't become idle.
            guard age <= staleAfter + 15 else { return nil }
        }
        // If state == .waiting, we do not expire it, it remains indefinitely.

        // The trajectory's own directory names it; the file is always
        // `transcript.jsonl`.
        let id = trajectory.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
            
        let detail: String
        switch state {
        case .busy: detail = L10n.t("Working")
        case .waiting: detail = waitingFor ?? L10n.t("Waiting")
        case .success: detail = L10n.t("Complete")
        case .idle: detail = L10n.t("Idle")
        }

        return AgentSession(
            id: "antigravity.\(id)",
            name: "Antigravity",
            detail: detail,
            state: state,
            waitingFor: waitingFor,
            since: modified
        )
    }
}
