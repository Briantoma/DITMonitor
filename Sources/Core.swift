import Foundation

enum JobState: String {
    case running, paused, finishing, succeeded, failed, cancelled

    var isFinished: Bool { self == .succeeded || self == .failed || self == .cancelled }
}

/// The full size of a job, read once from the project database. The log only ever names the
/// first 20 tasks of a job, so it cannot provide this.
struct JobInfo: Equatable {
    var title: String
    var sizes: [String: Double]
    var totalBytes: Double
    var totalTasks: Int
    var alreadyDoneBytes: Double
    var alreadyDoneTasks: Int
    /// The volume each file is copied from, under both spellings like sizes.
    var sources: [String: String] = [:]
    /// The volumes a verify job reads back: the card, the destination disks, or both.
    var verified: [String] = []
    private var counts: [String: Int] = [:]

    init(title: String = "", sizes: [String: Double] = [:], totalBytes: Double = 0, totalTasks: Int = 0,
         alreadyDoneBytes: Double = 0, alreadyDoneTasks: Int = 0) {
        self.title = title
        self.sizes = sizes
        self.totalBytes = totalBytes
        self.totalTasks = totalTasks
        self.alreadyDoneBytes = alreadyDoneBytes
        self.alreadyDoneTasks = alreadyDoneTasks
    }

    mutating func add(name: String, size: Double, isDone: Bool, source: String? = nil) {
        totalBytes += size
        totalTasks += 1
        if isDone {
            alreadyDoneBytes += size
            alreadyDoneTasks += 1
        }
        remember(name, size)
        let stem = (name as NSString).deletingPathExtension
        if stem != name { remember(stem, size) }
        if let source {
            sources[name] = source
            sources[stem] = source
        }
    }

    /// Averages repeated names: the log can't say which of them a line means, but the
    /// average still adds up to the right total once they have all finished.
    private mutating func remember(_ key: String, _ size: Double) {
        let count = counts[key, default: 0]
        sizes[key] = (sizes[key, default: 0] * Double(count) + size) / Double(count + 1)
        counts[key] = count + 1
    }

    /// The log gives some clips without their extension, as "D012C086_261030DU" for
    /// "D012C086_261030DU.MXF", so both spellings are kept.
    func size(of name: String) -> Double { sizes[name] ?? 0 }
}

struct Job: Identifiable {
    var id: String
    var url: String
    var kind: String
    var workflow: String?
    var info: JobInfo?
    var state = JobState.running
    var startedAt: Date
    var lastActivity: Date
    var endedAt: Date?
    var finishedNames: [String] = []
    var active: [String: Double] = [:]
    var phase: String?
    var speed: String?
    /// When each file in flight entered its copy phase, and the copy phases already over. Their
    /// sizes over these times give the real speed, which Silverstack's own figure overstates.
    var copyStarted: [String: Date] = [:]
    var copies: [(name: String, start: Date, end: Date)] = []
    var currentFile: String?
    /// The job's first file: a verify starts with its copy but only reads once files are copied.
    var workStarted: Date?
    /// How far a DaVinci Resolve render is, as Resolve reports it: it has no files to count.
    var renderedFraction: Double?
    var errors = 0
    var lastError: String?

    /// The Core Data store and row this job lives in: "x-coredata://STORE/CopyJob/p196".
    var databaseKey: (store: String, row: Int)? {
        let parts = url.replacingOccurrences(of: "x-coredata://", with: "").split(separator: "/")
        guard parts.count == 3, parts[2].hasPrefix("p"), let row = Int(parts[2].dropFirst()) else { return nil }
        return (String(parts[0]), row)
    }

    /// Silverstack 9 runs one verify job per destination disk, all named after the card, so the
    /// disk tells them apart. The volume named like the job is the card itself.
    var title: String {
        if kind == "Verify", let info, !info.verified.isEmpty {
            let disks = verifiedDisks
            if disks.count == 1 { return disks[0] }
            if disks.isEmpty { return "\(info.title) (card)" }
        }
        return info?.title ?? workflow ?? kindLabel
    }

    var verifiedDisks: [String] { info.map { info in info.verified.filter { $0 != info.title } } ?? [] }

    /// For a one-line row, which has no line underneath: a verify names the card as well as the
    /// disk it reads back, "A001_C001 → RAID_MASTER".
    var lineTitle: String {
        if let disk = verifyDisk, let info { return "\(info.title) → \(disk)" }
        return title
    }

    /// The one destination disk a verify reads back, nil for the card itself or several disks.
    var verifyDisk: String? {
        kind == "Verify" && verifiedDisks.count == 1 ? verifiedDisks[0] : nil
    }

    /// "Verify D004" under a disk's name, "Verify on 3 disks" when one job checks them all (Lab 8).
    var verifyLabel: String? {
        guard kind == "Verify", let info, !info.verified.isEmpty else { return nil }
        let disks = verifiedDisks
        if disks.count > 1 { return "Verify on \(disks.count) disks" }
        return disks.isEmpty ? nil : "Verify \(info.title)"
    }

    var kindLabel: String {
        switch kind {
        case "Copy": return "Offload"
        case "Render": return "Transcode"
        case "Resolve": return "Resolve render"
        case "Verify": return "Verify"
        case "DailiesUpload": return "Upload"
        default: return kind
        }
    }

    var doneBytes: Double {
        guard let info else { return 0 }
        let finished = finishedNames.reduce(0.0) { $0 + info.size(of: $1) }
        let inFlight = active.reduce(0.0) { $0 + info.size(of: $1.key) * $1.value }
        return min(info.alreadyDoneBytes + finished + inFlight, info.totalBytes)
    }

    var doneTasks: Int {
        let done = (info?.alreadyDoneTasks ?? 0) + finishedNames.count
        return info.map { min(done, $0.totalTasks) } ?? done
    }

    /// A render task's size in the database is its frame count, which weights progress
    /// correctly but must never be displayed as bytes.
    var showsBytes: Bool { !isRender && (info?.totalBytes ?? 0) > 0 }

    /// A Silverstack transcode or a DaVinci Resolve render: frames, not bytes, and blue when done.
    var isRender: Bool { kind == "Render" || kind == "Resolve" }

    /// Started but nothing logged yet, like a transcode waiting for its offload to finish.
    /// Silverstack has no queued state of its own: jobs turn "started" within a second of
    /// being scheduled, then can sit for over half an hour before their first task.
    var isWaiting: Bool { state == .running && currentFile == nil }
    /// A job under way takes two lines in the island and the menu: its names, then its progress.
    var showsProgressLine: Bool { !isWaiting && !state.isFinished }

    /// What a finished job averaged, in bytes per second: its bytes from its first file to its end.
    var averageSpeed: Double? {
        guard showsBytes, let info, let end = endedAt else { return nil }
        let bytes = info.totalBytes - info.alreadyDoneBytes
        let seconds = end.timeIntervalSince(workStarted ?? startedAt)
        return bytes > 0 && seconds >= 1 ? bytes / seconds : nil
    }

    /// 0...1 across the whole job, or nil when the total is unknown. Stays nil rather than
    /// guessing: a wrong percentage on an offload is worse than none.
    var fraction: Double? {
        if state == .succeeded { return 1 }
        if let renderedFraction { return renderedFraction }
        guard let info, info.totalTasks > 0 else { return nil }
        if info.totalBytes > 0 { return min(doneBytes / info.totalBytes, 1) }
        // Some jobs have no sizes in the database, so they count tasks instead.
        let inFlight = active.values.reduce(0, +)
        return min((Double(doneTasks) + inFlight) / Double(info.totalTasks), 1)
    }
}

/// What each side of the closed island can show.
enum NotchItem: String, CaseIterable {
    case none, ring, percent, remaining, speed, jobCount

    var label: String {
        switch self {
        case .none: return "Nothing"
        case .ring: return "Ring"
        case .percent: return "Percentage"
        case .remaining: return "Time left"
        case .speed: return "Speed"
        case .jobCount: return "Jobs"
        }
    }

    /// The widest text each item shows, so its room stays the same through a job. The
    /// percentage also shows "Done", "Queued" or "Stopped".
    var room: String? {
        switch self {
        case .none, .ring: return nil
        case .percent: return "Stopped"
        case .remaining: return "00m 00s"
        case .speed: return "000.0 MB/s"
        case .jobCount: return "0 jobs"
        }
    }

    /// Stored as "ring,none".
    static func list(_ text: String?, _ standard: [NotchItem]) -> [NotchItem] {
        guard let text else { return standard }
        let items = text.split(separator: ",").compactMap { NotchItem(rawValue: String($0)) }
        return items.count == 2 ? items : standard
    }
}

/// Speed and time left as shown, both from the same stretch of work so they always agree.
struct Readout: Equatable {
    static let stalled = "—"
    /// nil for jobs without byte sizes (renders), which keep Silverstack's own FPS.
    var speed: String?
    var remaining: String?
    /// The measured speed as a number, 0 when nothing moved, for adding jobs together.
    var bytesPerSecond: Double? = nil
    /// The time left in seconds, for finding the longest of several jobs.
    var secondsLeft: Double? = nil
}

/// The menu bar and the closed island give the longest time left of all running jobs: when
/// that has passed, everything is done. A job that hasn't moved while others do is waiting for one
/// of Silverstack's slots, so it is left out; "—" only when nothing at all is moving.
enum LongestRemaining {
    static func text(for jobs: [Job], following job: Job, readouts: [String: Readout]) -> String? {
        let working = jobs.filter { $0.state == .running && !$0.isWaiting }
        let seconds = working.compactMap { readouts[$0.id]?.secondsLeft }
        if let longest = seconds.max() { return Format.duration(longest) }
        if working.contains(where: { readouts[$0.id]?.remaining == Readout.stalled }) { return Readout.stalled }
        return job.state == .running ? readouts[job.id]?.remaining : nil
    }
}

/// A job's progress over its last 20 s of work. Until 20 s have passed it averages the last 3 s,
/// and shows nothing before that. Timed from the job's first file, not its start: Silverstack starts a verify
/// job at the same moment as its copy, so the start counted the whole copy as verify time.
struct Pace {
    static let window: TimeInterval = 20
    static let first: TimeInterval = 3
    private var samples: [(date: Date, bytes: Double, fraction: Double)] = []

    mutating func add(_ date: Date, bytes: Double, fraction: Double) {
        samples.append((date, bytes, fraction))
        // Keeps one sample from before the window, as its starting point.
        while samples.count > 2, samples[1].date <= date.addingTimeInterval(-Self.window) { samples.removeFirst() }
    }

    func readout(at now: Date, showsBytes: Bool) -> Readout? {
        guard let first = samples.first, let last = samples.last,
              now.timeIntervalSince(first.date) >= Self.first else { return nil }
        let window = now.timeIntervalSince(first.date) >= Self.window ? Self.window : Self.first
        let from = samples.last { $0.date <= now.addingTimeInterval(-window) } ?? first
        let seconds = now.timeIntervalSince(from.date), progress = last.fraction - from.fraction
        guard progress > 0, seconds > 0 else {
            return Readout(speed: showsBytes ? Readout.stalled : nil, remaining: Readout.stalled,
                           bytesPerSecond: showsBytes ? 0 : nil)
        }
        let rate = (last.bytes - from.bytes) / seconds, left = (1 - last.fraction) * seconds / progress
        return Readout(speed: showsBytes ? Format.speed(rate) : nil, remaining: Format.duration(left),
                       bytesPerSecond: showsBytes ? rate : nil, secondsLeft: left)
    }
}

/// The speed shown in the menu bar and the closed island while several jobs move bytes at once.
enum SpeedMode: String, CaseIterable {
    case total, average, slowest, fastest, first

    var label: String {
        switch self {
        case .total: return "Total"
        case .average: return "Average"
        case .slowest: return "Slowest"
        case .fastest: return "Fastest"
        case .first: return "First job"
        }
    }
}

/// Copy jobs and verify jobs are combined apart: a verify reading back a disk says nothing about
/// how fast cards are being copied. Uploads count with the copies.
enum CombinedSpeed {
    /// "1.84 GB/s" while only one kind runs; "Copy 1.84 GB/s · Verify 3.20 GB/s" with both when
    /// `both` is set, otherwise only the followed job's kind. A render keeps its own FPS.
    static func text(for jobs: [Job], following job: Job, readouts: [String: Readout], mode: SpeedMode,
                     both: Bool = true) -> String? {
        let own = job.shownSpeed(readouts[job.id])
        guard mode != .first, job.showsBytes else { return own }
        let copy = combine(jobs.filter { $0.kind != "Verify" }, readouts, mode)
        let verify = combine(jobs.filter { $0.kind == "Verify" }, readouts, mode)
        let isVerify = job.kind == "Verify", followed = isVerify ? verify : copy
        if both {
            if let copy, let verify { return "Copy \(copy) · Verify \(verify)" }
            // Only the other kind measured yet, as in a new job's first seconds: named, so it isn't taken for this one.
            if followed == nil, let other = isVerify ? copy : verify { return "\(isVerify ? "Copy" : "Verify") \(other)" }
        }
        return followed ?? own
    }

    /// nil until one of the jobs has been measured; "—" when none of them moved.
    static func combine(_ jobs: [Job], _ readouts: [String: Readout], _ mode: SpeedMode) -> String? {
        let measured = jobs.filter { $0.state == .running && !$0.isWaiting && $0.showsBytes }
            .compactMap { readouts[$0.id]?.bytesPerSecond }
        guard !measured.isEmpty else { return nil }
        // Jobs that haven't moved while others do are waiting for a slot: they don't count.
        let rates = measured.filter { $0 > 0 }
        if rates.isEmpty { return Readout.stalled }
        let total = rates.reduce(0, +)
        let value: Double
        switch mode {
        case .total, .first: value = total
        case .average: value = total / Double(rates.count)
        case .slowest: value = rates.min() ?? 0
        case .fastest: value = rates.max() ?? 0
        }
        return value > 0 ? Format.speed(value) : Readout.stalled
    }
}

extension Job {
    /// "Copy", "Verify", "Transcode" or "Upload", shown beside the card name.
    var kindTag: String {
        switch kind {
        case "Copy": return "Copy"
        case "Render": return "Transcode"
        case "DailiesUpload": return "Upload"
        default: return kind
        }
    }

    /// An offload's real copy speed: the bytes of the files it finished copying in the last
    /// minute over the time spent copying them, leaving out the time each file then spends being
    /// verified, which made the speed swing. nil before a file has finished copying.
    func copySpeed(now: Date, within window: TimeInterval = 60) -> Double? {
        guard kind == "Copy", let info else { return nil }
        var copying: TimeInterval = 0, bytes = 0.0, reach = Date.distantPast
        for copy in copies.filter({ now.timeIntervalSince($0.end) <= window }).sorted(by: { $0.start < $1.start }) {
            copying += max(copy.end.timeIntervalSince(max(copy.start, reach)), 0)
            reach = max(reach, copy.end)
            bytes += info.size(of: copy.name)
        }
        return copying >= 1 && bytes > 0 ? bytes / copying : nil
    }

    /// The measured speed, Silverstack's FPS for one of its transcodes, which have no byte sizes,
    /// or the FPS worked out for a Resolve render.
    func shownSpeed(_ readout: Readout?) -> String? {
        guard state == .running else { return nil }
        return showsBytes || kind == "Resolve" ? readout?.speed : speed
    }
}

/// Follows Silverstack's log and turns it into jobs. Holds no AppKit so it can be tested on
/// recorded logs.
final class Tracker {
    private(set) var jobs: [Job] = []
    private(set) var recent: [Job] = []
    private static let recentLimit = 16
    private var pendingWorkflow: String?
    private var workflowNames: [String: String] = [:]
    private var declaredJobs: [String] = []
    /// Job lines this parser no longer understands: a sign Silverstack changed its log format.
    private(set) var unrecognised = 0

    private static let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSZ"
        return formatter
    }()
    private static let transition = pattern(#"x-coredata://([^ ]*/(\w+)Job/[\w-]+) com\.pomfort\.workState\.(\w+) -> com\.pomfort\.workState\.(\w+)"#)
    private static let taskLine = pattern(#"(MSG|FIN|ERR): \w+TaskExecution <(.*?)>(?: |$)(.*)$"#)
    private static let progress = pattern(#"\[prog\s*\] (\d+)%"#)
    private static let speed = pattern(#"\[spd\s*\] ([\d.]+ \w+)"#)
    private static let phase = pattern(#"\[info\s*\] (\w+)"#)
    private static let errorText = pattern(#"Code=-?\d+ "(.*?)" UserInfo"#)
    private static let quoted = pattern(#""([^"]+)""#)

    private static func pattern(_ text: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: text)
    }

    private static func groups(_ regex: NSRegularExpression, _ text: String) -> [String]? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return (0..<match.numberOfRanges).map {
            Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? ""
        }
    }

    func ingest(_ line: String) {
        if line.contains("<JBSTE>") { return handleTransition(line) }
        if line.contains("scheduling for workflow `") {
            pendingWorkflow = line.components(separatedBy: "`").dropFirst().first
            return
        }
        if line.contains("scheduled job(s) for workflow:") {
            let range = NSRange(line.startIndex..., in: line)
            for match in Self.quoted.matches(in: line, range: range) {
                if let id = Range(match.range(at: 1), in: line), let name = pendingWorkflow {
                    workflowNames[String(line[id])] = name
                }
            }
            return
        }
        guard let tag = Self.tag(in: line) else {
            if Self.isTaskMessage(line) { unrecognised += 1 }
            return
        }
        if line.contains("tasks will be executed in the following buckets") {
            declaredJobs.append(tag)
        } else if line.contains("TaskExecution <") {
            handleTask(line, jobID: tag)
        }
    }

    /// The job id from "<JBX:Z2z.dij>" or a task's own "<Z2z.dij.bN9>".
    private static func tag(in line: String) -> String? {
        guard line.count > 32, let open = line.firstIndex(of: "<"),
              let close = line[open...].firstIndex(of: ">") else { return nil }
        let tag = line[line.index(after: open)..<close]
        if tag.hasPrefix("JBX:") { return String(tag.dropFirst(4)) }
        let parts = tag.split(separator: ".")
        return parts.count == 3 ? "\(parts[0]).\(parts[1])" : nil
    }

    private static func date(_ line: String) -> Date? {
        guard line.count > 30 else { return nil }
        return dates.date(from: String(line.dropFirst(2).prefix(28)))
    }

    private static func isTaskMessage(_ line: String) -> Bool {
        line.contains("TaskExecution <") && (line.contains("MSG: ") || line.contains("FIN: ") || line.contains("ERR: "))
    }

    private func handleTransition(_ line: String) {
        guard let parts = Self.groups(Self.transition, line) else {
            if line.contains("state transition") { unrecognised += 1 }
            return
        }
        let url = "x-coredata://" + parts[1], kind = parts[2], from = parts[3], to = parts[4]
        let date = Self.date(line) ?? Date()

        if to == "started" && from == "scheduled" {
            let id = declaredJobs.isEmpty ? url : declaredJobs.removeFirst()
            jobs.removeAll { $0.url == url }
            recent.removeAll { $0.url == url }
            jobs.append(Job(id: id, url: url, kind: kind, workflow: workflowNames[id],
                            startedAt: date, lastActivity: date))
            return
        }
        guard let index = jobs.firstIndex(where: { $0.url == url }) else { return }
        jobs[index].lastActivity = date
        switch to {
        case "started": jobs[index].state = .running
        case "willSuspend", "suspended": jobs[index].state = .paused
        case "execCompl": jobs[index].state = .finishing
        case "finishedSuccessfully": finish(index, .succeeded, date)
        case "finishedUnsuccessfully": finish(index, .failed, date)
        case "aborted": finish(index, .cancelled, date)
        default: break
        }
    }

    private func finish(_ index: Int, _ state: JobState, _ date: Date) {
        jobs[index].state = state
        jobs[index].endedAt = date
        jobs[index].active = [:]
        recent.insert(jobs[index], at: 0)
        recent = Array(recent.prefix(Self.recentLimit))
    }

    private func handleTask(_ line: String, jobID: String) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard let parts = Self.groups(Self.taskLine, line) else {
            if Self.isTaskMessage(line) { unrecognised += 1 }
            return
        }
        let verb = parts[1], name = parts[2], rest = parts[3]
        let date = Self.date(line)
        if let date { jobs[index].lastActivity = date }
        if verb != "MSG", let start = jobs[index].copyStarted.removeValue(forKey: name), verb == "FIN", let date {
            // No verify step: the copy phase ends with the file.
            endCopy(index, name, start, date)
        }

        switch verb {
        case "FIN":
            jobs[index].active[name] = nil
            jobs[index].finishedNames.append(name)
        case "ERR":
            jobs[index].active[name] = nil
            jobs[index].errors += 1
            jobs[index].lastError = Self.groups(Self.errorText, rest)?[1]
        default:
            jobs[index].currentFile = name
            if jobs[index].workStarted == nil { jobs[index].workStarted = date }
            // Threads log independently, so a progress line can arrive after its file's FIN.
            if let percent = Self.groups(Self.progress, rest).flatMap({ Double($0[1]) }),
               !jobs[index].finishedNames.contains(name) {
                jobs[index].active[name] = percent / 100
            }
            if let phase = Self.groups(Self.phase, rest)?[1] {
                jobs[index].phase = phase
                if let date {
                    if phase == "copy" && jobs[index].copyStarted[name] == nil { jobs[index].copyStarted[name] = date }
                    if phase != "copy", let start = jobs[index].copyStarted.removeValue(forKey: name) {
                        endCopy(index, name, start, date)
                    }
                }
            }
            if let speed = Self.groups(Self.speed, rest)?[1] {
                jobs[index].speed = speed.hasSuffix("FPS") ? speed : speed + "/s"
            }
        }
    }

    private func endCopy(_ index: Int, _ name: String, _ start: Date, _ end: Date) {
        jobs[index].copies.append((name, start, end))
        if jobs[index].copies.count > 200 { jobs[index].copies.removeFirst(100) }
    }

    func setInfo(_ info: JobInfo, forJob id: String) {
        if let index = recent.firstIndex(where: { $0.id == id }) { recent[index].info = info }
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        // The database already marks tasks finished in this run as done; those are counted
        // from the log, so only tasks done by an earlier attempt stay in the "already" figures.
        var info = info
        let names = jobs[index].finishedNames
        info.alreadyDoneBytes = max(0, info.alreadyDoneBytes - names.reduce(0.0) { $0 + info.size(of: $1) })
        info.alreadyDoneTasks = max(0, info.alreadyDoneTasks - names.count)
        jobs[index].info = info
    }

    /// Removes finished jobs once they have been on show for a while. Failures stay.
    func prune(now: Date, finishedFor keep: TimeInterval) {
        jobs.removeAll { job in
            guard job.state != .failed, let ended = job.endedAt else { return false }
            return now.timeIntervalSince(ended) >= keep
        }
    }

    /// After reading old logs: anything finished is history, and a job from before this run of
    /// Silverstack was cut off by a crash or quit. Silence proves nothing, as a queued job
    /// can wait a long time without logging.
    func pruneAfterScan(silverstackStarted: Date?) {
        jobs.removeAll { job in
            if job.state.isFinished { return true }
            if let silverstackStarted { return job.startedAt < silverstackStarted }
            return false
        }
    }

    func dismiss(_ id: String) { jobs.removeAll { $0.id == id } }
    func clear() { jobs.removeAll() }
}

struct VolumeStatus: Identifiable, Equatable {
    var id: String { path }
    var path: String
    var name: String
    /// Remembers a volume between mounts. The disk UUID rather than the name, so hiding one
    /// "Untitled" card can't hide every other card that happens to share the name.
    var key: String
    var freeBytes: Double
    var totalBytes: Double
    var ingested = false
    var transcoded = false
}

/// One line of the recent list. A reel's offload and transcode share a line, so its two
/// ticks sit side by side. Anything that went wrong keeps a line of its own.
struct RecentRow: Identifiable {
    var jobs: [Job]

    var id: String { jobs[0].id }
    var title: String { jobs[0].title }
    var hasGreenTick: Bool { jobs.contains { $0.state == .succeeded && !$0.isRender } }
    var hasBlueTick: Bool { jobs.contains { $0.state == .succeeded && $0.isRender } }
    var offload: Job? { jobs.first { $0.kind == "Copy" } }

    private static func canShare(_ job: Job) -> Bool {
        job.state == .succeeded && (job.kind == "Copy" || job.kind == "Render")
    }

    /// Keeps the order given, so a reel sits where its newest job would.
    static func group(_ jobs: [Job]) -> [RecentRow] {
        var rows: [RecentRow] = []
        for job in jobs {
            if canShare(job), let index = rows.firstIndex(where: { canShare($0.jobs[0]) && $0.title == job.title }) {
                rows[index].jobs.append(job)
            } else {
                rows.append(RecentRow(jobs: [job]))
            }
        }
        return rows
    }
}

/// How many past jobs the menu bar menu lists.
enum PastJobsShown: String, CaseIterable {
    case today, week, last5, last10, last20

    var label: String {
        switch self {
        case .today: return "Today"
        case .week: return "This week"
        case .last5: return "Last 5"
        case .last10: return "Last 10"
        case .last20: return "Last 20"
        }
    }

    /// Rows newest first, as RecentRow.group keeps them.
    func pick(_ rows: [RecentRow], now: Date, calendar: Calendar = .current) -> [RecentRow] {
        func ended(_ row: RecentRow) -> Date { row.jobs[0].endedAt ?? .distantPast }
        switch self {
        case .today: return rows.filter { calendar.isDate(ended($0), inSameDayAs: now) }
        case .week: return rows.filter { calendar.isDate(ended($0), equalTo: now, toGranularity: .weekOfYear) }
        case .last5: return Array(rows.prefix(5))
        case .last10: return Array(rows.prefix(10))
        case .last20: return Array(rows.prefix(20))
        }
    }
}

/// A finished job as saved between launches, so "This week" survives a restart or an update.
struct PastJob: Codable, Equatable {
    var id, url, kind: String
    var workflow, title: String?
    var state: String
    var started, ended: Date
    var work: Date?
    var bytes: Double
    var tasks: Int
    var verified: [String]

    static let keep: TimeInterval = 14 * 86400
    static let limit = 300

    init(_ job: Job) {
        id = job.id; url = job.url; kind = job.kind; workflow = job.workflow; title = job.info?.title
        state = job.state.rawValue; started = job.startedAt; ended = job.endedAt ?? job.lastActivity; work = job.workStarted
        bytes = job.info?.totalBytes ?? 0; tasks = job.info?.totalTasks ?? 0; verified = job.info?.verified ?? []
    }

    var job: Job {
        var job = Job(id: id, url: url, kind: kind, workflow: workflow, startedAt: started, lastActivity: ended)
        job.state = JobState(rawValue: state) ?? .succeeded
        job.endedAt = ended
        job.workStarted = work
        if let title {
            job.info = JobInfo(title: title, totalBytes: bytes, totalTasks: tasks)
            job.info?.verified = verified
        }
        return job
    }

    /// The newest copy of each job wins; newest first, the last 14 days, at most 300.
    static func merge(_ finished: [Job], into saved: [PastJob], now: Date) -> [PastJob] {
        var byID = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for job in finished { byID[job.id] = PastJob(job) }
        return Array(byID.values.filter { now.timeIntervalSince($0.ended) <= keep }
            .sorted { $0.ended > $1.ended }.prefix(limit))
    }
}

extension Array where Element == VolumeStatus {
    func visible(hidden: Set<String>) -> [VolumeStatus] { filter { !hidden.contains($0.key) } }
}

/// What Silverstack has on record for a card: files from successful copy jobs, and the
/// transcodes that belong to those jobs.
struct IngestRecord: Equatable {
    var copied: [String: Double] = [:]
    var rendered: Set<String> = []
    var renderPending = false
}

/// Decides the volume ticks. A green tick reads as "safe to format", and Silverstack can't
/// tell apart two cards with the same name and size, so the files actually on the card are
/// what count: one that Silverstack didn't copy, at that path and size, means no tick.
enum VolumeCheck {
    private static let clipExtensions: Set<String> = ["mov", "mp4", "mxf", "r3d", "braw", "ari", "arx", "mts"]
    private static let sequence = try! NSRegularExpression(pattern: #"^(.*?)(\d+)-(\d+)(#+)(\.[^.]*)?$"#)

    /// Silverstack records a numbered run of files as one task, like "C0012T1-1##.JPG" for
    /// "C0012T01.JPG", with the size of the whole run.
    private static func expand(_ path: String) -> [String]? {
        let range = NSRange(path.startIndex..., in: path)
        guard path.contains("#"), let match = sequence.firstMatch(in: path, range: range) else { return nil }
        func group(_ index: Int) -> String { Range(match.range(at: index), in: path).map { String(path[$0]) } ?? "" }
        guard let first = Int(group(2)), let last = Int(group(3)), first <= last, last - first < 100_000 else { return nil }
        let width = group(4).count
        return (first...last).map {
            let digits = String($0)
            return group(1) + String(repeating: "0", count: max(0, width - digits.count)) + digits + group(5)
        }
    }

    /// Files are checked as they are read so a large drive can stop at the first mismatch.
    /// Pass paths relative to the volume, starting with "/".
    static func isIngested(_ record: IngestRecord, files: AnySequence<(path: String, size: Double)>) -> Bool {
        var runs: [String: String] = [:]
        var runSizes: [String: Double] = [:]
        for (path, size) in record.copied {
            guard let names = expand(path) else { continue }
            names.forEach { runs[$0] = path }
            runSizes[path] = size
        }
        var sawFile = false
        var found: [String: Double] = [:]
        for file in files {
            sawFile = true
            if let run = runs[file.path] {
                found[run, default: 0] += file.size
            } else if record.copied[file.path] != file.size {
                return false
            }
        }
        return sawFile && found.allSatisfy { runSizes[$0.key] == $0.value }
    }

    static func isTranscoded(_ record: IngestRecord, paths: [String]) -> Bool {
        guard !record.rendered.isEmpty, !record.renderPending else { return false }
        let done = Set(record.rendered.map { stem($0) })
        return paths.filter(isClip).allSatisfy { done.contains(stem($0)) }
    }

    private static func isClip(_ path: String) -> Bool {
        clipExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    private static func stem(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
    }
}

enum Format {
    static func bytes(_ value: Double) -> String {
        if value >= 1e12 { return String(format: "%.2f TB", value / 1e12) }
        if value >= 1e9 { return String(format: "%.1f GB", value / 1e9) }
        return String(format: "%.0f MB", value / 1e6)
    }

    static func ago(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds) / 60)m ago" }
        if seconds < 86400 { return "\(Int(seconds) / 3600)h ago" }
        return "\(Int(seconds) / 86400)d ago"
    }

    /// Rounds down, so nothing shows 100% until Silverstack reports the job finished.
    static func percent(_ fraction: Double) -> Int { min(Int(fraction * 100), 99) }

    /// In Silverstack's own style: "466.6 MB/s", "3.21 GB/s".
    static func speed(_ bytesPerSecond: Double) -> String {
        bytesPerSecond >= 1e9 ? String(format: "%.2f GB/s", bytesPerSecond / 1e9)
            : String(format: "%.1f MB/s", bytesPerSecond / 1e6)
    }

    static func fps(_ framesPerSecond: Double) -> String {
        framesPerSecond >= 100 ? "\(Int(framesPerSecond.rounded())) FPS" : String(format: "%.1f FPS", framesPerSecond)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \(total % 3600 / 60)m"
    }
}

/// What the menu bar item shows while a job runs, picked in its menu.
struct MenuBarOptions: OptionSet {
    let rawValue: Int
    static let percent = MenuBarOptions(rawValue: 1 << 0)
    static let remaining = MenuBarOptions(rawValue: 1 << 1)
    static let jobCount = MenuBarOptions(rawValue: 1 << 2)
    static let wheel = MenuBarOptions(rawValue: 1 << 3)
    static let speed = MenuBarOptions(rawValue: 1 << 4)

    /// The figures in the pill, in their standard order. The wheel is the pill's left end, so it stays first.
    static let figures: [MenuBarOptions] = [.percent, .speed, .remaining, .jobCount]

    var key: String {
        switch self {
        case .percent: return "percent"
        case .speed: return "speed"
        case .remaining: return "remaining"
        case .jobCount: return "jobs"
        default: return "wheel"
        }
    }

    var title: String {
        switch self {
        case .percent: return "Percentage"
        case .speed: return "Speed"
        case .remaining: return "Time left"
        case .jobCount: return "Jobs"
        default: return "Wheel"
        }
    }

    /// Stored as "speed,percent,remaining,jobs". Missing figures go at the end, so an order saved
    /// by an older version still holds every one.
    static func order(_ text: String?) -> [MenuBarOptions] {
        var order: [MenuBarOptions] = []
        for key in (text ?? "").split(separator: ",") {
            if let figure = figures.first(where: { $0.key == key }), !order.contains(figure) { order.append(figure) }
        }
        return order + figures.filter { !order.contains($0) }
    }

    /// Moves a figure to where another one is, as when dragged over it.
    static func move(_ figure: MenuBarOptions, to target: MenuBarOptions, in order: [MenuBarOptions]) -> [MenuBarOptions] {
        guard figure != target, let from = order.firstIndex(of: figure), let to = order.firstIndex(of: target) else { return order }
        var order = order
        order.remove(at: from)
        order.insert(figure, at: to)
        return order
    }
}

/// Which app's jobs the menu bar follows first when Silverstack and DaVinci Resolve both run.
enum MenuBarFirst: String, CaseIterable {
    case silverstack, resolve

    var label: String { self == .silverstack ? "Silverstack" : "DaVinci Resolve" }
}

enum MenuBarStatus {
    /// The jobs with the chosen app's first, each app's keeping their order.
    static func ordered(_ jobs: [Job], first: MenuBarFirst) -> [Job] {
        guard first == .resolve else { return jobs }
        return jobs.filter { $0.kind == "Resolve" } + jobs.filter { $0.kind != "Resolve" }
    }

    /// The job the menu bar follows: the first one actually copying or rendering.
    static func active(_ jobs: [Job]) -> Job? { jobs.first { !$0.state.isFinished && !$0.isWaiting } }

    static func text(for jobs: [Job], options: MenuBarOptions, readouts: [String: Readout],
                     speedMode: SpeedMode = .first, order: [MenuBarOptions] = MenuBarOptions.figures) -> String {
        guard let job = active(jobs) else { return "" }
        let parts: [String?] = order.filter { options.contains($0) }.map { figure in
            switch figure {
            case .percent: return job.fraction.map { "\(Format.percent($0))%" }
            case .speed: return CombinedSpeed.text(for: jobs, following: job, readouts: readouts, mode: speedMode)
            case .remaining: return LongestRemaining.text(for: jobs, following: job, readouts: readouts)
            case .jobCount:
                let count = jobs.filter { !$0.state.isFinished }.count
                return "\(count) job\(count == 1 ? "" : "s")"
            default: return nil
            }
        }
        return parts.compactMap { $0 }.joined(separator: " · ")
    }

}

enum CardGroup: String, CaseIterable {
    case camera, audio, other

    var label: String {
        switch self {
        case .camera: return "Camera cards"
        case .audio: return "Audio cards"
        case .other: return "Other sources"
        }
    }
}

/// Which cards belong to which group, and each group's minimum copy speed in MB/s. A group's
/// entries are camera letters (one letter) and full volume names, as typed in Settings.
struct CardRules: Equatable {
    var entries: [CardGroup: [String]]
    var minimum: [CardGroup: Double]

    static let standard = CardRules(entries: [.camera: ["A", "B", "C", "D", "E", "F", "G", "H"], .audio: ["CANTAR_SD"]],
                                    minimum: [.camera: 500, .audio: 40, .other: 150])

    /// A name entry matches the start of the card name (CANTAR_SD, CANTAR_SD_2); otherwise the camera letter, the first letter of a reel-style name like
    /// A015CAZH, D902_261103 or E004. Anything else (SSD_01, DJI, A6MT3_20TB) is another source.
    func group(of volume: String) -> CardGroup {
        let name = volume.uppercased()
        for group in [CardGroup.camera, .audio]
        where entries[group, default: []].contains(where: { $0.count > 1 && name.hasPrefix($0) }) { return group }
        let start = Array(name.prefix(4))
        guard start.count == 4, start[0].isASCII, start[0].isLetter,
              start.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) else { return .other }
        for group in [CardGroup.camera, .audio] where entries[group, default: []].contains(String(start[0])) { return group }
        return .other
    }

    func text(for group: CardGroup) -> String { entries[group, default: []].joined(separator: ", ") }

    /// Comma-separated, upper case, once, and taken away from the other group.
    mutating func setEntries(_ text: String, for group: CardGroup) {
        var clean: [String] = []
        for part in text.split(separator: ",") {
            let entry = part.trimmingCharacters(in: .whitespaces).uppercased()
            if !entry.isEmpty && !clean.contains(entry) { clean.append(entry) }
        }
        entries[group] = clean
        for other in [CardGroup.camera, .audio] where other != group {
            entries[other] = entries[other, default: []].filter { !clean.contains($0) }
        }
    }
}

struct SlowCard: Equatable {
    var jobID: String
    var card: String
    var group: CardGroup
    var speed: Double
    var minimum: Double

    var key: String { "\(jobID)|\(card)" }
    var text: String { "Slow: \(Int(speed)) MB/s (min \(Int(minimum))) · \(card)" }
}

/// Measures each card's real copy speed from file sizes and copy-phase times. A finished copy
/// gives the exact speed. A file still copying can only be as fast as its size over the time so
/// far, so once that falls under the minimum the card is certainly slow, even on a long clip.
final class SpeedWatch {
    static let settle: TimeInterval = 30
    static let recent: TimeInterval = 60

    func update(jobs: [Job], rules: CardRules, now: Date) -> [SlowCard] {
        var slow: [SlowCard] = []
        for job in jobs where job.state == .running {
            guard let info = job.info else { continue }
            var cards = Set<String>()
            for name in job.copyStarted.keys { if let card = info.sources[name] { cards.insert(card) } }
            for copy in job.copies where now.timeIntervalSince(copy.end) <= Self.recent {
                if let card = info.sources[copy.name] { cards.insert(card) }
            }
            for card in cards {
                let group = rules.group(of: card)
                let minimum = rules.minimum[group] ?? 0
                guard let speed = Self.speed(of: card, in: job, info: info, minimum: minimum, now: now),
                      speed < minimum else { continue }
                slow.append(SlowCard(jobID: job.id, card: card, group: group, speed: speed, minimum: minimum))
            }
        }
        return slow.sorted { $0.key < $1.key }
    }

    /// MB/s, or nil while there isn't 30 seconds of copying to judge by.
    private static func speed(of card: String, in job: Job, info: JobInfo, minimum: Double, now: Date) -> Double? {
        let flying = job.copyStarted.filter { info.sources[$0.key] == card }
        if !flying.isEmpty, flying.values.allSatisfy({ now.timeIntervalSince($0) >= settle }) {
            // Several files at once add up, so the bound stays above the card's real speed.
            let bound = flying.reduce(0.0) { $0 + info.size(of: $1.key) / now.timeIntervalSince($1.value) } / 1e6
            if bound < minimum { return bound }
        }
        let done = job.copies.filter { info.sources[$0.name] == card && now.timeIntervalSince($0.end) <= recent }
        // Only time spent copying counts: the card sits idle while a clip is verified.
        var copying: TimeInterval = 0
        var reach = Date.distantPast
        for copy in done.sorted(by: { $0.start < $1.start }) {
            copying += max(copy.end.timeIntervalSince(max(copy.start, reach)), 0)
            reach = max(reach, copy.end)
        }
        guard copying >= settle else { return nil }
        return done.reduce(0.0) { $0 + info.size(of: $1.name) } / copying / 1e6
    }
}

extension MenuBarStatus {
    /// The text a readout part keeps room for, so the pill changes size less often: two-digit
    /// percentages and seconds, and speeds up to 999.9 MB/s. Digits are all the same width.
    static func room(for part: String) -> String {
        if part.hasSuffix("%"), part.count <= 3 { return "00%" }
        if part.hasSuffix("/s") && !part.hasSuffix("FPS/s") { return "000.0 MB/s" }
        let words = part.split(separator: " ")
        if let last = words.last, last.count == 2, last.hasSuffix("s"), last.first?.isNumber == true {
            return (words.dropLast().map(String.init) + ["0" + last]).joined(separator: " ")
        }
        return part
    }

    /// Numbers sit at the right of their room, so the units ("%", "MB/s", "s") stay in one place.
    static func alignsRight(_ part: String) -> Bool {
        if part.hasSuffix("%") || part.hasSuffix("/s") { return true }
        guard let last = part.split(separator: " ").last, let unit = last.last, "hms".contains(unit) else { return false }
        return last.dropLast().allSatisfy(\.isNumber) && last.count > 1
    }
}

enum PillTone: Equatable {
    case neutral, orange, red, green
}

extension MenuBarStatus {
    /// The worst state across all jobs: red for file errors or a failed job, orange for a slow card
    /// or a job gone quiet, and green only in the moments after the last job succeeds.
    static func tone(for jobs: [Job], slow: Bool, green: Bool, quietAfter: TimeInterval, now: Date) -> PillTone {
        let going = jobs.filter { !$0.state.isFinished }
        if jobs.contains(where: { $0.state == .failed }) || going.contains(where: { $0.errors > 0 }) { return .red }
        let quiet = going.contains { Quiet.isStuck($0, among: going, after: quietAfter, now: now) }
        if slow || quiet { return .orange }
        return green ? .green : .neutral
    }
}

/// A running job with no log line for a while. While another job is still moving it is waiting for
/// one of Silverstack's slots, as verifies do, rather than stuck: only when nothing moves is it stuck,
/// which turns the menu bar and the job orange.
enum Quiet {
    static func isSilent(_ job: Job, after: TimeInterval, now: Date) -> Bool {
        job.state == .running && !job.isWaiting && now.timeIntervalSince(job.lastActivity) >= after
    }

    static func isStuck(_ job: Job, among jobs: [Job], after: TimeInterval, now: Date) -> Bool {
        isSilent(job, after: after, now: now)
            && !jobs.contains { $0.id != job.id && $0.state == .running && !$0.isWaiting && !isSilent($0, after: after, now: now) }
    }

    static func isWaitingForSlot(_ job: Job, among jobs: [Job], after: TimeInterval, now: Date) -> Bool {
        isSilent(job, after: after, now: now) && !isStuck(job, among: jobs, after: after, now: now)
    }
}

/// Where the pill is in its one-second opening, from 0 (closed) to 1 (open): the circle fades in,
/// then widens, each part of the text fading in once it fits whole. Closing fades the text out
/// first, then runs the same curve backwards.
struct PillShape: Equatable {
    var alpha: Double
    var widen: Double

    init(openness: Double) {
        func part(_ start: Double, _ length: Double) -> Double {
            openness >= start + length ? 1 : max((openness - start) / length, 0)
        }
        alpha = part(0, 0.3)
        widen = 1 - pow(1 - part(0.3, 0.7), 3)
    }
}

/// One job in DaVinci Resolve's render queue, as Resolve's own scripting tool reports it.
struct ResolveRender: Equatable {
    var id: String
    var status: String
    var percent: Double
    var msLeft: Double?
    var msTaken: Double?
    var frames: Int
    /// "C007C001_261204VB.mxf and more" for clips rendered one by one.
    var output: String
    var timeline: String

    /// The script that prints the queue, run by Resolve's `fuscript`. Lines start with a tag so
    /// the tool's own banner is skipped.
    static let script = """
    local resolve = Resolve()
    if not resolve then return end
    local project = resolve:GetProjectManager():GetCurrentProject()
    if not project then return end
    local function clean(v) return (tostring(v or ""):gsub("[\\t\\n]", " ")) end
    print("BMRQ\\t" .. tostring(project:IsRenderingInProgress()))
    for _, job in ipairs(project:GetRenderJobList() or {}) do
      local s = project:GetRenderJobStatus(job.JobId) or {}
      print(table.concat({"BMRJ", clean(job.JobId), clean(s.JobStatus), clean(s.CompletionPercentage),
        clean(s.EstimatedTimeRemainingInMs), clean(s.TimeTakenToRenderInMs),
        clean((tonumber(job.MarkOut) or 0) - (tonumber(job.MarkIn) or 0) + 1),
        clean(job.OutputFilename), clean(job.TimelineName)}, "\\t"))
    end
    """

    /// The queue and whether Resolve is rendering, nil when Resolve didn't answer.
    static func parse(_ text: String) -> (rendering: Bool, jobs: [ResolveRender])? {
        var rendering: Bool?
        var jobs: [ResolveRender] = []
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if fields.first == "BMRQ", fields.count >= 2 { rendering = fields[1] == "true" }
            guard fields.first == "BMRJ", fields.count >= 9, !fields[1].isEmpty else { continue }
            jobs.append(ResolveRender(id: fields[1], status: fields[2], percent: Double(fields[3]) ?? 0,
                                      msLeft: Double(fields[4]), msTaken: Double(fields[5]),
                                      frames: Int(Double(fields[6]) ?? 0), output: fields[7], timeline: fields[8]))
        }
        return rendering.map { ($0, jobs) }
    }

    /// The first clip, "C007C001_261204VB + more", or the timeline when the output has no name.
    var title: String {
        var name = output, more = false
        if name.hasSuffix(" and more") {
            name = String(name.dropLast(" and more".count))
            more = true
        }
        name = (name as NSString).deletingPathExtension
        if name.isEmpty { return timeline.isEmpty ? "Resolve render" : timeline }
        return more ? "\(name) + more" : name
    }

    /// Rendering, or queued for a background render. A plain "Ready" job sits in the queue until
    /// someone renders it, so it only counts as queued while Resolve is rendering.
    func state(rendering: Bool) -> JobState? {
        switch status {
        case "Rendering": return .running
        case "Complete": return .succeeded
        case "Failed": return .failed
        case "Cancelled": return .cancelled
        case "Ready": return rendering ? .running : nil
        default: return status.hasPrefix("Ready") || status.hasPrefix("Queued") ? .running : nil
        }
    }
}

/// Turns Resolve's render queue into jobs beside Silverstack's. Renders already finished when the
/// app first sees them are history, left out; one that finishes while followed goes to past jobs.
final class ResolveQueue {
    private(set) var jobs: [Job] = []
    private(set) var recent: [Job] = []
    private var followed: [String: Job] = [:]
    private var rates: [String: [(date: Date, fps: Double)]] = [:]
    /// Resolve's own time left for each render, in seconds.
    private var left: [String: Double] = [:]
    private var dismissed = Set<String>()
    static let fpsWindow: TimeInterval = 20

    func update(_ renders: [ResolveRender], rendering: Bool, now: Date, keepFinished: TimeInterval = 8) {
        var live: [Job] = []
        for render in renders {
            let id = "resolve-\(render.id)"
            guard let state = render.state(rendering: rendering), !dismissed.contains(id) else { continue }
            var job = followed[id]
            if job == nil {
                // Finished before it was ever seen running.
                if state.isFinished { continue }
                job = Job(id: id, url: "", kind: "Resolve", workflow: render.timeline, startedAt: now, lastActivity: now)
            }
            guard var job else { continue }
            job.info = JobInfo(title: render.title, totalTasks: max(render.frames, 0))
            let isRendering = render.status == "Rendering"
            job.currentFile = isRendering ? render.output : nil
            job.renderedFraction = isRendering ? min(max(render.percent / 100, 0), 1) : nil
            if isRendering {
                // Resolve is working on it: never quiet, even when 1% takes longer than 20 s.
                job.lastActivity = now
                if let left = render.msLeft, left > 0, render.frames > 0, render.percent < 100 {
                    let fps = (1 - render.percent / 100) * Double(render.frames) / (left / 1000)
                    rates[id, default: []].append((now, fps))
                }
                rates[id] = rates[id]?.filter { now.timeIntervalSince($0.date) <= Self.fpsWindow }
            } else {
                rates[id] = nil
            }
            if state.isFinished && !job.state.isFinished {
                job.endedAt = now
                if let taken = render.msTaken, taken > 0 { job.startedAt = now.addingTimeInterval(-taken / 1000) }
                job.lastActivity = now
                recent.insert(job, at: 0)
            }
            job.state = state
            left[id] = isRendering ? render.msLeft.map { $0 / 1000 } : nil
            followed[id] = job
            // Failed ones stay until cleared, like Silverstack's.
            if !state.isFinished || state == .failed || now.timeIntervalSince(job.endedAt ?? now) < keepFinished {
                live.append(job)
            }
        }
        // Removed from Resolve's queue: no longer followed.
        let listed = Set(renders.map { "resolve-\($0.id)" })
        followed = followed.filter { listed.contains($0.key) }
        recent = Array(recent.prefix(16))
        jobs = live
    }

    /// Resolve gone: nothing of its is running any more.
    func clear() {
        jobs = []
        followed = followed.filter { $0.value.state.isFinished }
        rates = [:]
        left = [:]
    }

    func dismiss(_ id: String) {
        dismissed.insert(id)
        jobs.removeAll { $0.id == id }
    }

    /// FPS averaged over the last 20 s, from Resolve's frames left over its time left, and that time left.
    func readout(for id: String) -> Readout? {
        guard let job = followed[id], job.state == .running, job.renderedFraction != nil else { return nil }
        let seconds = left[id]
        let samples = rates[id] ?? []
        let fps = samples.isEmpty ? nil : samples.map(\.fps).reduce(0, +) / Double(samples.count)
        return Readout(speed: fps.map(Format.fps), remaining: seconds.map(Format.duration),
                       bytesPerSecond: nil, secondsLeft: seconds)
    }
}
