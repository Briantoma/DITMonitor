import Foundation

/// What can be sent to a phone, each with its own switch in Settings.
enum PhoneEvent: String, CaseIterable, Codable {
    case allDone, failed, slow, stuck, eachFinished, resolveDone, resolveFailed

    var label: String {
        switch self {
        case .allDone: return "All jobs done"
        case .failed: return "A job fails or stops"
        case .slow: return "Slow copy"
        case .stuck: return "A job is stuck for 2 minutes"
        case .eachFinished: return "Each job finished"
        case .resolveDone: return "Resolve render done"
        case .resolveFailed: return "Resolve render failed"
        }
    }

    /// The noisy ones stay off until chosen: a day of offloads makes dozens of jobs.
    static let standard: Set<PhoneEvent> = [.allDone, .failed, .slow, .stuck, .resolveFailed]
}

struct PhoneMessage: Equatable {
    var event: PhoneEvent
    var title: String
    var body: String
    var urgent = false
    var created: Date

    /// What the page's service worker shows. `sent` is added by the sender.
    func payload(mac: String) -> [String: Any] {
        ["title": "\(title)", "body": body, "mac": mac, "time": Int(created.timeIntervalSince1970), "tag": event.rawValue]
    }
}

/// Turns what the island shows into messages for the phone: each job that ends, slow cards, jobs
/// stuck for 2 minutes with nothing else moving, and a summary once everything is done. Jobs
/// already over when DIT Monitor starts are not announced.
final class PhoneWatch {
    static let stuckAfter: TimeInterval = 120
    /// Silverstack pauses a few seconds between an offload and its transcodes: "All jobs done"
    /// waits for a minute with nothing running or queued.
    static let idleAfter: TimeInterval = 60
    static let namesShown = 5

    private var started = false
    private var seenEnded = Set<String>()
    private var notifiedSlow = Set<String>()
    private var stuck = Set<String>()
    private var sessionStart: Date?
    private var sessionEnded: [Job] = []
    private var idleSince: Date?
    /// Silverstack 9 verifies a card once per destination disk: the phone hears once, when the
    /// card's last verify is over.
    private var verifiesDone: [String: [Job]] = [:]

    func update(live: [Job], finished: [Job], slow: [SlowCard], now: Date) -> [PhoneMessage] {
        var seen = Set<String>()
        let all = (live + finished).filter { seen.insert($0.id).inserted }
        let ended = all.filter { $0.state.isFinished }
        guard started else {
            started = true
            seenEnded = Set(ended.map(\.id))
            notifiedSlow = Set(slow.map(\.key))
            return []
        }
        var messages: [PhoneMessage] = []
        let busy = live.filter { !$0.state.isFinished }
        if !busy.isEmpty, sessionStart == nil { sessionStart = busy.map(\.startedAt).min() ?? now }
        for job in ended where seenEnded.insert(job.id).inserted {
            if sessionStart == nil { sessionStart = job.startedAt }
            sessionEnded.append(job)
            if job.state == .succeeded, job.kind == "Verify", let card = job.info?.title {
                verifiesDone[card, default: []].append(job)
            } else if let message = endMessage(job, now: now) {
                messages.append(message)
            }
        }
        for (card, done) in verifiesDone where !busy.contains(where: { $0.kind == "Verify" && $0.info?.title == card }) {
            verifiesDone[card] = nil
            messages.append(Self.verifiedMessage(card: card, jobs: done, now: now))
        }
        for card in slow where notifiedSlow.insert(card.key).inserted {
            messages.append(PhoneMessage(event: .slow, title: "🐢 Slow copy: \(card.card)",
                                         body: "\(Int(card.speed)) MB/s, under the \(Int(card.minimum)) MB/s minimum for \(card.group.label.lowercased())",
                                         created: now))
        }
        let stuckNow = Set(busy.filter { Quiet.isStuck($0, among: busy, after: Self.stuckAfter, now: now) }.map(\.id))
        for job in busy where stuckNow.contains(job.id) && !stuck.contains(job.id) {
            messages.append(PhoneMessage(event: .stuck, title: "⚠️ No progress for 2 min",
                                         body: "\(job.kindTag) \(job.lineTitle)", urgent: true, created: now))
        }
        stuck = stuckNow
        if busy.isEmpty, sessionStart != nil {
            let since = idleSince ?? now
            idleSince = since
            if now.timeIntervalSince(since) >= Self.idleAfter {
                if let summary = Self.summary(sessionEnded, now: now) { messages.append(summary) }
                sessionStart = nil
                sessionEnded = []
                idleSince = nil
            }
        } else {
            idleSince = nil
        }
        return messages
    }

    private func endMessage(_ job: Job, now: Date) -> PhoneMessage? {
        let took = job.endedAt.map { Format.duration($0.timeIntervalSince(job.startedAt)) }
        if job.kind == "Resolve" {
            if job.state == .succeeded {
                let frames = job.info.map { "\($0.totalTasks) frames" }
                return PhoneMessage(event: .resolveDone, title: "🎬 Render done: \(job.title)",
                                    body: [frames, took].compactMap { $0 }.joined(separator: " · "), created: now)
            }
            return PhoneMessage(event: .resolveFailed, title: "\(job.state == .failed ? "❌ Render failed" : "⏹ Render stopped"): \(job.title)",
                                body: job.workflow ?? "", urgent: true, created: now)
        }
        switch job.state {
        case .succeeded:
            let size = job.showsBytes ? job.info.map { Format.bytes($0.totalBytes) } : nil
            let average = job.averageSpeed.map { "avg " + Format.speed($0) }
            return PhoneMessage(event: .eachFinished, title: "✅ \(job.kindTag) done: \(job.lineTitle)",
                                body: [size, took, average].compactMap { $0 }.joined(separator: " · "), created: now)
        case .failed:
            return PhoneMessage(event: .failed, title: "❌ \(job.kindTag) failed: \(job.lineTitle)",
                                body: job.lastError ?? "\(job.errors) error\(job.errors == 1 ? "" : "s")", urgent: true, created: now)
        case .cancelled:
            return PhoneMessage(event: .failed, title: "⏹ \(job.kindTag) stopped: \(job.lineTitle)",
                                body: job.workflow ?? "", urgent: true, created: now)
        default:
            return nil
        }
    }

    /// "✅ Verify done: A001 → RAID, SHUTTLE", once all of a card's verifies are over: the size of
    /// one copy, the time from the first to the last, and each disk's average read speed.
    static func verifiedMessage(card: String, jobs: [Job], now: Date) -> PhoneMessage {
        // Lab 8 checks every disk in one job; the card itself has none of its own.
        var seen = Set<String>()
        let disks = jobs.flatMap { $0.verifiedDisks.isEmpty ? ["card"] : $0.verifiedDisks }.filter { seen.insert($0).inserted }
        let start = jobs.map { $0.workStarted ?? $0.startedAt }.min() ?? now
        let end = jobs.compactMap(\.endedAt).max() ?? now
        let size = jobs.first(where: \.showsBytes)?.info.map { Format.bytes($0.totalBytes) }
        let speeds = jobs.compactMap(\.averageSpeed)
        let average = speeds.isEmpty ? nil : "avg " + Format.speed(speeds.reduce(0, +) / Double(speeds.count)) + (jobs.count > 1 ? " per disk" : "")
        return PhoneMessage(event: .eachFinished, title: "✅ Verify done: \(card) → \(disks.joined(separator: ", "))",
                            body: [size, Format.duration(end.timeIntervalSince(start)), average].compactMap { $0 }.joined(separator: " · "),
                            created: now)
    }

    /// "✅ All jobs done" with the cards, their size, the Resolve renders and the time taken.
    static func summary(_ jobs: [Job], now: Date) -> PhoneMessage? {
        guard !jobs.isEmpty else { return nil }
        let renders = jobs.filter { $0.kind == "Resolve" }
        let silverstack = jobs.filter { $0.kind != "Resolve" }
        let offloads = silverstack.filter { $0.kind == "Copy" }
        // The cards copied; without an offload, the jobs themselves.
        let cards = unique((offloads.isEmpty ? silverstack : offloads).map { $0.info?.title ?? $0.title })
        let bytes = offloads.filter { $0.state == .succeeded }.compactMap { $0.info?.totalBytes }.reduce(0, +)
        let failed = jobs.filter { $0.state == .failed || $0.state == .cancelled }.count
        let start = jobs.map(\.startedAt).min() ?? now
        let end = jobs.compactMap(\.endedAt).max() ?? now
        var parts: [String] = []
        if !cards.isEmpty { parts.append(names(cards)) }
        if bytes > 0 { parts.append(Format.bytes(bytes)) }
        if !renders.isEmpty { parts.append("Resolve: \(names(unique(renders.map(\.title))))") }
        parts.append(Format.duration(end.timeIntervalSince(start)))
        let title = failed == 0 ? "✅ All jobs done" : "⚠️ Jobs done · \(failed) failed or stopped"
        return PhoneMessage(event: .allDone, title: title, body: parts.joined(separator: " · "), urgent: failed > 0, created: now)
    }

    /// "A001, A002, B001 +3 more".
    static func names(_ list: [String]) -> String {
        let shown = list.prefix(namesShown).joined(separator: ", ")
        return list.count > namesShown ? "\(shown) +\(list.count - namesShown) more" : shown
    }

    private static func unique(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
}

/// What the phone page shows live: the island's rows, then today's finished jobs.
struct LiveStatus: Codable, Equatable {
    struct Row: Codable, Equatable {
        var title: String
        var kind: String
        /// running, waiting, failed, stopped or done.
        var state: String
        var percent: Int?
        var speed: String?
        var left: String?
        var ended: Int?
        var started: Int?
        /// Shown when a finished row is tapped: [label, value] pairs.
        var details: [[String]]?
    }

    var v = 1
    var mac: String
    var at: Int
    /// Live progress was switched off on the Mac: the page says so instead of old rows.
    var off = false
    var jobs: [Row] = []
    var done: [Row] = []

    static func make(mac: String, jobs: [Job], recent: [Job], readouts: [String: Readout], now: Date) -> LiveStatus {
        func row(_ job: Job) -> Row {
            let state: String
            switch job.state {
            case .succeeded: state = "done"
            case .failed: state = "failed"
            case .cancelled: state = "stopped"
            default: state = job.isWaiting ? "waiting" : "running"
            }
            let running = state == "running"
            return Row(title: job.lineTitle, kind: job.kindTag, state: state,
                       percent: running ? job.fraction.map(Format.percent) : nil,
                       speed: running ? job.shownSpeed(readouts[job.id]) : nil,
                       left: running ? readouts[job.id]?.remaining : nil,
                       ended: job.endedAt.map { Int($0.timeIntervalSince1970) },
                       started: running ? nil : Int(job.startedAt.timeIntervalSince1970),
                       details: job.state.isFinished ? details(job) : nil)
        }
        let today = Calendar.current.startOfDay(for: now)
        let finished = recent.filter { ($0.endedAt ?? $0.lastActivity) >= today }
        return LiveStatus(mac: mac, at: Int(now.timeIntervalSince1970),
                          jobs: jobs.filter { $0.state != .succeeded }.map(row),
                          done: finished.prefix(20).map(row))
    }

    /// Changes worth sending at once rather than at the next minute: a job starting, waiting,
    /// finishing or failing.
    /// Every running job has a speed: Pace gives none for a job's first 3 s, or "—" while nothing moved.
    var measured: Bool { jobs.allSatisfy { $0.state != "running" || ($0.speed != nil && $0.speed != Readout.stalled) } }

    var shape: String { jobs.map { "\($0.title)|\($0.state)" }.joined(separator: ",") + "#" + String(done.count) }
}

extension LiveStatus {
    /// What a finished job's row shows when tapped on the phone page.
    static func details(_ job: Job) -> [[String]] {
        var lines: [[String]] = []
        if let card = job.info?.title, job.kind == "Verify" {
            lines.append(["Card", card])
            if let disk = job.verifyDisk { lines.append(["Disk", disk]) }
        }
        if let info = job.info {
            if job.showsBytes { lines.append(["Size", Format.bytes(info.totalBytes)]) }
            if info.totalTasks > 0 {
                lines.append([job.isRender ? (job.kind == "Resolve" ? "Frames" : "Clips") : "Files", String(info.totalTasks)])
            }
        }
        if let end = job.endedAt { lines.append(["Took", Format.duration(end.timeIntervalSince(job.workStarted ?? job.startedAt))]) }
        if let average = job.averageSpeed { lines.append(["Average speed", Format.speed(average)]) }
        if job.errors > 0 { lines.append(["Errors", String(job.errors)]) }
        if let error = job.lastError { lines.append(["Last error", error]) }
        if let workflow = job.workflow, job.kind == "Resolve" || job.state != .succeeded { lines.append(["Note", workflow]) }
        return lines
    }
}
