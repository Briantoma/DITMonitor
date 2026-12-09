import SwiftUI
import AppKit
import ServiceManagement
import Combine
import UserNotifications
import DiskArbitration

@main
enum Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// One Tracker per log folder, so Lab and XT running together can't mix their lines.
final class LogSource {
    let follower: LogFollower
    let tracker = Tracker()
    var lastLookup: [String: Date] = [:]
    var lookedUpRecent: Set<String> = []

    init(folder: URL) { follower = LogFollower(folder: folder) }
}

/// Lists mounted volumes and works out their ticks. Only volumes Silverstack has on record as
/// a source are read, and only their file listing.
enum VolumeScanner {
    static func scan() -> [VolumeStatus] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeUUIDStringKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return mounted.filter { $0.path.hasPrefix("/Volumes/") && !isDiskImage($0) }.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            let total = values.volumeTotalCapacity ?? 0
            let name = values.volumeName ?? url.lastPathComponent
            var status = VolumeStatus(path: url.path, name: name, key: values.volumeUUIDString ?? name,
                                      freeBytes: Double(values.volumeAvailableCapacity ?? 0), totalBytes: Double(total))
            if let record = ProjectDatabase.ingestRecord(label: status.name, capacity: Int64(total)) {
                let walk = AnySequence { files(in: url) }
                status.ingested = VolumeCheck.isIngested(record, files: walk)
                if status.ingested {
                    status.transcoded = VolumeCheck.isTranscoded(record, paths: walk.map(\.path))
                }
            }
            return status
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static let session = DASessionCreate(kCFAllocatorDefault)

    /// Mounted DMGs, like an installer, are never cards or backup drives.
    private static func isDiskImage(_ url: URL) -> Bool {
        guard let session, let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let description = DADiskCopyDescription(disk) as? [CFString: Any] else { return false }
        return description[kDADiskDescriptionDeviceModelKey] as? String == "Disk Image"
    }

    private static func files(in volume: URL) -> AnyIterator<(path: String, size: Double)> {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        let walker = FileManager.default.enumerator(at: volume, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        let root = volume.resolvingSymlinksInPath().path
        return AnyIterator {
            while let file = walker?.nextObject() as? URL {
                guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                let path = String(file.resolvingSymlinksInPath().path.dropFirst(root.count))
                return (path, Double(values.fileSize ?? 0))
            }
            return nil
        }
    }
}

final class Store: ObservableObject {
    static let keepFinished: TimeInterval = 8
    static let silentAfter: TimeInterval = 20
    static let settleDelay: TimeInterval = 5

    @Published var jobs: [Job] = [] { didSet { remember() } }
    @Published var recentJobs: [Job] = []
    @Published var volumes: [VolumeStatus] = []
    @Published var hiddenVolumes = Set(UserDefaults.standard.stringArray(forKey: "hiddenVolumes") ?? [])
    @Published var isEditingVolumes = false
    @Published var demoJobs: [Job]? { didSet { remember() } }
    @Published var isHovering = false
    @Published var opensAtLogin = SMAppService.mainApp.status == .enabled
    @Published var now = Date()
    @Published var slow: [SlowCard] = []
    /// Speed and time left per job, changed only every few seconds (Settings) so they can be read.
    @Published private(set) var readouts: [String: Readout] = [:]
    private var paces: [String: Pace] = [:]
    private var lastReadout = Date.distantPast
    /// How far the island has grown out of the notch, and how visible its contents are.
    @Published var islandGrowth: CGFloat = 1
    @Published var islandContent: Double = 1
    /// The last job on show, kept the moment the list changes so the island can fade and shrink
    /// away with it after the list has emptied, without a frame of nothing in between.
    private(set) var lastPrimary: Job?

    private func remember() {
        if let primary { lastPrimary = primary }
    }
    @Published var logProblem: String?

    private var sources: [LogSource] = []
    private var timer: Timer?
    private let silverstackBundles = "com.pomfort.Silverstack"
    private let scanQueue = DispatchQueue(label: "volume-scan")
    private var isScanning = false
    private var scanAgain = false
    private let speedWatch = SpeedWatch()
    /// DaVinci Resolve's render queue, listed with Silverstack's jobs.
    let resolve = ResolveQueue()
    private let resolveReader = ResolveReader()
    private var resolveMisses = 0
    /// Turns job changes into messages for the phones added in Settings.
    private let phoneWatch = PhoneWatch()
    private var lastFinished: [String] = []
    /// Finished jobs kept between launches, newest first.
    private var saved: [PastJob] = UserDefaults.standard.data(forKey: "pastJobs.saved")
        .flatMap { try? JSONDecoder().decode([PastJob].self, from: $0) } ?? []
    /// When past jobs were last cleared from the menu.
    private var pastJobsCleared = UserDefaults.standard.object(forKey: "pastJobs.cleared") as? Date ?? .distantPast
    private var notifiedSlow = Set<String>()
    private var seenFinished = Set<String>()

    var shown: [Job] { demoJobs ?? jobs }
    /// Finished jobs newest first, leaving out any still on show as a live row.
    var recent: [RecentRow] {
        let live = Set(shown.map(\.id))
        let prefs = Preferences.shared
        guard prefs.showPastJobs else { return [] }
        // The clock itself: `now` stands still between jobs.
        return prefs.pastJobs.pick(RecentRow.group(recentJobs.filter { !live.contains($0.id) }), now: Date())
    }
    var running: [Job] { shown.filter { !$0.isWaiting } }
    var queued: [Job] { shown.filter(\.isWaiting) }
    static let listedJobs = 20
    /// The open island's job list: one line per job, running first, then a count of the rest.
    var listed: (compact: [Job], more: Int) {
        let all = running + queued
        return (Array(all.prefix(Self.listedJobs)), max(all.count - Self.listedJobs, 0))
    }
    var failed: [Job] { shown.filter { $0.state == .failed } }
    var primary: Job? { running.first { !$0.state.isFinished } ?? queued.first ?? shown.last }

    func start() {
        recentJobs = saved.map(\.job)
        findSources()
        // Common modes, so progress keeps moving while the menu bar menu is open.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refreshVolumes() }
        }
        refreshVolumes()
    }

    /// Looked for again while none is found, as Silverstack makes its log folder on first launch.
    private func findSources() {
        let root = Testing.logRoot ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        sources = folders.filter { $0.lastPathComponent.hasPrefix("Silverstack ") }.map(LogSource.init)
        for source in sources {
            source.follower.readRecent().forEach(source.tracker.ingest)
            source.tracker.pruneAfterScan(silverstackStarted: silverstackStarted)
        }
        // Only jobs ending from now on are announced.
        seenFinished.formUnion(sources.flatMap(\.tracker.recent).map(\.id))
    }

    func slowCard(_ job: Job) -> SlowCard? { slow.first { $0.jobID == job.id } }

    /// Runs one scan at a time, off the main thread, as cards can be slow to read.
    func refreshVolumes() {
        guard !isScanning else {
            scanAgain = true
            return
        }
        isScanning = true
        scanQueue.async { [weak self] in
            let found = VolumeScanner.scan()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanning = false
                if found != self.volumes { self.volumes = found }
                if self.scanAgain {
                    self.scanAgain = false
                    self.refreshVolumes()
                }
            }
        }
    }

    private var silverstackIsRunning: Bool {
        if Testing.logRoot != nil { return true }
        return NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.hasPrefix(silverstackBundles) == true
        }
    }

    /// The oldest running copy, so a job belonging to either of Lab and XT is kept.
    private var silverstackStarted: Date? {
        if Testing.logRoot != nil { return nil }
        return NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier?.hasPrefix(silverstackBundles) == true }
            .compactMap(\.launchDate).min()
    }

    private func tick() {
        // Nothing on screen needs the clock, so leave the view alone between jobs.
        if !shown.isEmpty || isHovering { now = Date() }
        measure()
        let running = silverstackIsRunning
        if sources.isEmpty && running { findSources() }
        for source in sources {
            source.follower.readNew().forEach(source.tracker.ingest)
            // A job can't be progressing once the app has gone; a crash writes no end state.
            if !running { source.tracker.clear() }
            source.tracker.prune(now: Date(), finishedFor: Self.keepFinished)
            lookUpSizes(source)
        }
        followResolve()
        let combined = sources.flatMap(\.tracker.jobs) + resolve.jobs
        if combined.map(\.signature) != jobs.map(\.signature) { jobs = combined }
        let prefs = Preferences.shared
        var nowSlow = speedWatch.update(jobs: combined, rules: prefs.rules, now: Date())
        if let demo = demoSlow() { nowSlow.append(demo) }
        // With the warning off nothing turns orange for speed and nothing is announced.
        if !prefs.notifySlow { nowSlow = [] }
        if nowSlow != slow { slow = nowSlow }
        for card in nowSlow where notifiedSlow.insert(card.key).inserted {
            Notifier.post(id: "slow-\(card.key)", title: "Slow copy: \(card.card)",
                          body: "\(Int(card.speed)) MB/s, under the \(Int(card.minimum)) MB/s minimum for \(card.group.label.lowercased()).")
        }
        let problem: String? = !running ? nil
            : sources.isEmpty ? "Silverstack is running but its log folder can't be found"
            : sources.map(\.tracker.unrecognised).reduce(0, +) > 50 ? "Silverstack's log has changed: progress may be missing"
            : nil
        if problem != logProblem {
            logProblem = problem
            if let problem, prefs.notifyLogs { Notifier.post(id: "logs", title: "DIT Monitor can't follow Silverstack", body: problem) }
        }
        let finished = sources.flatMap(\.tracker.recent) + resolve.recent
        if finished.map(\.signature) != lastFinished {
            lastFinished = finished.map(\.signature)
            for job in finished where seenFinished.insert(job.id).inserted && prefs.notifyJobs { announce(job) }
            // Jobs that ended before the list was last cleared stay out of it.
            saved = PastJob.merge(finished.filter { ($0.endedAt ?? $0.lastActivity) > pastJobsCleared }, into: saved, now: Date())
            if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "pastJobs.saved") }
            recentJobs = saved.map(\.job)
            refreshVolumes()
            // The log can get ahead of the database saving the job as finished.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) { [weak self] in self?.refreshVolumes() }
        }
        let messages = phoneWatch.update(live: combined, finished: finished, slow: nowSlow, now: Date())
        if !messages.isEmpty { PhoneCenter.shared.handle(messages, slowWarningOn: prefs.notifySlow) }
        let phone = PhoneCenter.shared
        if phone.live && !phone.phones.isEmpty {
            phone.update(LiveStatus.make(mac: phone.shownMacName, jobs: combined, recent: recentJobs, readouts: readouts, now: Date()),
                         busy: combined.contains { !$0.state.isFinished })
        }
    }

    /// Reads Resolve's queue while Resolve is open. A few unanswered reads in a row, as when
    /// Resolve quits or its scripting is off, empty its jobs.
    private func followResolve() {
        guard Preferences.shared.followResolve, Testing.logRoot == nil, resolveReader.isResolveOpen else {
            if !resolve.jobs.isEmpty { resolve.clear() }
            return
        }
        resolveReader.read(now: Date()) { [weak self] result in
            guard let self else { return }
            if let result {
                self.resolveMisses = 0
                self.resolve.update(result.jobs, rendering: result.rendering, now: Date(), keepFinished: Self.keepFinished)
            } else {
                self.resolveMisses += 1
                if self.resolveMisses >= 3 { self.resolve.clear() }
            }
        }
    }

    /// Samples every working job, then refreshes what's shown when it's due, or at once when a
    /// job gets its first figures or loses them.
    private func measure() {
        let date = Date()
        let working = shown.filter { $0.state == .running && !$0.isWaiting && $0.info != nil }
        // A pause or a finish starts the measure afresh.
        paces = paces.filter { id, _ in working.contains { $0.id == id } }
        for job in working { paces[job.id, default: Pace()].add(date, bytes: job.doneBytes, fraction: job.fraction ?? 0) }
        var fresh: [String: Readout] = [:]
        for job in working {
            // Resolve gives its own time left; its FPS is worked out from that.
            if job.kind == "Resolve" {
                if let readout = resolve.readout(for: job.id) { fresh[job.id] = readout }
                continue
            }
            guard var readout = paces[job.id]?.readout(at: date, showsBytes: job.showsBytes) else { continue }
            // An offload shows its copy speed while it is moving; a stall still shows as "—".
            if (readout.bytesPerSecond ?? 0) > 0, let copy = job.copySpeed(now: date) {
                readout.speed = Format.speed(copy)
                readout.bytesPerSecond = copy
            }
            fresh[job.id] = readout
        }
        let due = date.timeIntervalSince(lastReadout) >= Preferences.shared.refreshInterval - 0.25
        if due || Set(fresh.keys) != Set(readouts.keys) {
            lastReadout = date
            if fresh != readouts { readouts = fresh }
        }
    }

    private func announce(_ job: Job) {
        let outcome = job.state == .succeeded ? "finished" : job.state == .failed ? "failed" : "stopped"
        Notifier.post(id: "end-\(job.id)", title: "\(job.kindLabel) \(outcome)", body: job.title, alarm: job.state != .succeeded)
    }

    private func lookUpSizes(_ source: LogSource) {
        for job in source.tracker.jobs where job.info == nil && !job.state.isFinished {
            guard now.timeIntervalSince(source.lastLookup[job.id] ?? .distantPast) >= 2,
                  let key = job.databaseKey else { continue }
            source.lastLookup[job.id] = now
            if let info = ProjectDatabase.info(store: key.store, row: key.row) {
                source.tracker.setInfo(info, forJob: job.id)
            }
        }
        // Jobs found by the startup scan finished before anything asked for their sizes.
        for job in source.tracker.recent where job.info == nil && !source.lookedUpRecent.contains(job.id) {
            source.lookedUpRecent.insert(job.id)
            if let key = job.databaseKey, let info = ProjectDatabase.info(store: key.store, row: key.row) {
                source.tracker.setInfo(info, forJob: job.id)
            }
        }
    }

    /// Empties the past jobs, also those Silverstack's log still holds, until new ones finish.
    func clearPastJobs() {
        clearFailedJobs()
        pastJobsCleared = Date()
        UserDefaults.standard.set(pastJobsCleared, forKey: "pastJobs.cleared")
        saved = []
        UserDefaults.standard.removeObject(forKey: "pastJobs.saved")
        recentJobs = []
    }

    var visibleVolumes: [VolumeStatus] { volumes.visible(hidden: hiddenVolumes) }
    /// Every volume while choosing what to hide, otherwise only the ones left showing.
    var listedVolumes: [VolumeStatus] { isEditingVolumes ? volumes : visibleVolumes }

    func toggleHidden(_ volume: VolumeStatus) {
        if hiddenVolumes.remove(volume.key) == nil { hiddenVolumes.insert(volume.key) }
        UserDefaults.standard.set(hiddenVolumes.sorted(), forKey: "hiddenVolumes")
    }

    func toggleLogin() {
        do {
            if opensAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            NSAlert(error: error).runModal()
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Failed jobs stay until cleared, keeping the menu bar red and the island open.
    func clearFailedJobs() {
        for job in failed {
            sources.forEach { $0.tracker.dismiss(job.id) }
            resolve.dismiss(job.id)
        }
        if demoJobs?.contains(where: { $0.state == .failed }) == true { demoJobs = nil }
        tick()
    }

    static let demoCard = "A001"

    /// The demo copies from a camera card at its shown speed, so it warns when that is under the
    /// camera minimum in Settings, as a real copy would.
    private func demoSlow() -> SlowCard? {
        guard let demo = demoJobs?.first(where: { $0.id == "demo" }), demo.state == .running, demo.phase == "copy",
              let speed = demo.speed?.split(separator: " ").first.flatMap({ Double($0) }) else { return nil }
        let rules = Preferences.shared.rules
        let group = rules.group(of: Self.demoCard), minimum = rules.minimum[group] ?? 0
        return speed < minimum ? SlowCard(jobID: demo.id, card: Self.demoCard, group: group, speed: speed, minimum: minimum) : nil
    }

    func runDemo() {
        // Each demo may warn again.
        notifiedSlow.remove("demo|\(Self.demoCard)")
        let started = Date()
        func job(_ fraction: Double) -> Job {
            var job = Job(id: "demo", url: "", kind: "Copy", workflow: "Demo Workflow",
                          startedAt: started.addingTimeInterval(-60), lastActivity: Date())
            // Sized so the measured speed comes out at the logged 466.6 MB/s: 5% a second.
            job.info = JobInfo(title: "DEMO_REEL_A001", sizes: ["A001C007.MOV": 9.332e9], totalBytes: 9.332e9, totalTasks: 24)
            job.active = ["A001C007.MOV": fraction]
            job.phase = fraction < 0.6 ? "copy" : "verify"
            job.speed = "466.6 MB/s"
            job.currentFile = "A001C007.MOV"
            if fraction >= 1 {
                job.state = .succeeded
                job.endedAt = Date()
            }
            return job
        }
        func waiting(_ id: String, _ kind: String, _ disk: String?) -> Job {
            var job = Job(id: id, url: "", kind: kind, startedAt: started.addingTimeInterval(-60), lastActivity: Date())
            job.info = JobInfo(title: "DEMO_REEL_A001", sizes: ["A001C007.MOV": 9.332e9], totalBytes: 9.332e9, totalTasks: 24)
            job.info?.verified = disk.map { [$0] } ?? []
            return job
        }
        // A second offload and a verify run alongside, so the combined speed, the longest time
        // left and the kind beside each name can be seen.
        func other(_ id: String, _ kind: String, _ title: String, _ file: String, _ size: Double, _ fraction: Double) -> Job {
            var job = Job(id: id, url: "", kind: kind, workflow: "Demo Workflow",
                          startedAt: started.addingTimeInterval(-60), lastActivity: Date())
            job.info = JobInfo(title: title, sizes: [file: size], totalBytes: size, totalTasks: 12)
            if kind == "Verify" { job.info?.verified = ["BACKUP_1"] }
            job.active = [file: min(fraction, 1)]
            job.phase = kind == "Verify" ? "verify" : "copy"
            job.currentFile = file
            if fraction >= 1 {
                job.state = .succeeded
                job.endedAt = Date()
            }
            return job
        }
        func alongside(_ fraction: Double) -> [Job] {
            [other("demo-b", "Copy", "DEMO_REEL_B001", "B001C003.MOV", 4.0e9, fraction * 0.9 + 0.1),
             other("demo-verify-run", "Verify", "DEMO_REEL_A000", "A000C012.MOV", 12.0e9, fraction * 0.7 + 0.3)]
        }
        let queued = [waiting("demo-verify-1", "Verify", "BACKUP_2"), waiting("demo-queued", "Render", nil)]
        var fraction = 0.0
        demoJobs = [job(0)] + alongside(0) + queued
        let demo = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            fraction = min(fraction + 0.005, 1)
            self.demoJobs = [job(fraction)] + alongside(fraction) + (fraction < 1 ? queued : [])
            if fraction >= 1 {
                timer.invalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.demoJobs = nil }
            }
        }
        RunLoop.main.add(demo, forMode: .common)
    }
}

enum Notifier {
    static func post(id: String, title: String, body: String, alarm: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if alarm { content.sound = .default }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}

extension Job {
    /// Enough to tell whether the island needs redrawing.
    var signature: String {
        "\(id)|\(state)|\(Int(lastActivity.timeIntervalSince1970 * 2))|\(info != nil)|\(errors)|\(isWaiting)"
    }
}

struct IslandMetrics {
    var notchWidth: CGFloat
    var height: CGFloat
    var hasNotch = true
    var left: [NotchItem] = [.ring, .none]
    var right: [NotchItem] = [.percent, .none]
    var expandedWidth: CGFloat = 460
    /// The open island never runs off the bottom of the screen: past jobs and volumes scroll instead.
    var maxHeight: CGFloat = .greatestFiniteMagnitude
    /// Either side of the notch is as wide as the wider one, so the notch stays centred. Without a
    /// notch the two sides sit next to each other.
    var leftWidth: CGFloat { hasNotch ? max(Self.width(of: left), Self.width(of: right)) : Self.width(of: left) }
    var rightWidth: CGFloat { hasNotch ? leftWidth : Self.width(of: right) }
    var gap: CGFloat { hasNotch ? notchWidth : 0 }
    var collapsedWidth: CGFloat { leftWidth + gap + rightWidth }
    /// Where the island grows from: the notch itself, or nothing on a screen without one.
    var startWidth: CGFloat { hasNotch ? notchWidth : 0 }

    static let itemFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    static let itemSpacing: CGFloat = 6

    /// The room an item keeps, measured on its widest text.
    static func width(of item: NotchItem) -> CGFloat {
        if item == .ring { return 20 }
        guard let room = item.room else { return 0 }
        return ceil((room as NSString).size(withAttributes: [.font: itemFont]).width) + 2
    }

    /// 12 points from the outer edge and 8 from the notch.
    static func width(of items: [NotchItem]) -> CGFloat {
        let shown = items.filter { $0 != .none }
        guard !shown.isEmpty else { return 0 }
        return 20 + shown.map(width(of:)).reduce(0, +) + itemSpacing * CGFloat(shown.count - 1)
    }

    /// The open island's full height for what the store holds, and how much of it is past jobs and volumes.
    func expanded(_ store: Store) -> (height: CGFloat, lists: CGFloat) {
        let listed = store.listed, hovering = store.isHovering
        let recent = hovering ? store.recent.count : 0
        let volumes: Int? = hovering && Preferences.shared.showVolumes && !store.volumes.isEmpty ? store.listedVolumes.count : nil
        let height = Self.expandedHeight(compact: listed.compact.count,
                                         twoLine: listed.compact.filter(\.showsProgressLine).count, more: listed.more > 0, failed: !store.failed.isEmpty,
                                         recent: recent, volumes: volumes, hovering: hovering,
                                         warning: store.logProblem != nil, top: self.height)
        let lists = (recent > 0 ? 26 + CGFloat(recent) * 26 : 0) + (volumes.map { 26 + CGFloat($0) * 26 } ?? 0)
        return (height, lists)
    }

    static let rowHeight: CGFloat = 26
    static let twoLineRowHeight: CGFloat = 42

    static func expandedHeight(compact: Int, twoLine: Int = 0, more: Bool, failed: Bool, recent: Int, volumes: Int?, hovering: Bool,
                               warning: Bool, top: CGFloat) -> CGFloat {
        func list(_ rows: Int) -> CGFloat { rows > 0 ? 26 + CGFloat(rows) * 26 : 0 }
        let controls: CGFloat = hovering ? 34 + (warning ? 34 : 0) : 0
        let volumeHeight = volumes.map { 26 + CGFloat($0) * 26 } ?? 0
        let compactHeight: CGFloat = compact > 0 || more ? 8 + CGFloat(compact) * rowHeight + CGFloat(twoLine) * (twoLineRowHeight - rowHeight) + (more ? 22 : 0) + (failed ? 26 : 0) : 0
        return top + compactHeight + list(recent) + volumeHeight + controls + 12
    }
}

/// One side of the closed island: its items in order, each in a fixed room. Shared with the
/// preview in Settings.
struct NotchSide<Ring: View>: View {
    let items: [NotchItem]
    let texts: [NotchItem: String]
    let color: Color
    let leading: Bool
    @ViewBuilder let ring: () -> Ring

    var body: some View {
        HStack(spacing: IslandMetrics.itemSpacing) {
            ForEach(Array(items.filter { $0 != .none }.enumerated()), id: \.offset) { _, item in
                if item == .ring {
                    ring().frame(width: 20, height: 20)
                } else {
                    Text(texts[item] ?? "")
                        .font(Font(IslandMetrics.itemFont))
                        .foregroundColor(color)
                        .lineLimit(1)
                        .frame(width: IslandMetrics.width(of: item), alignment: .trailing)
                }
            }
        }
        .padding(.leading, leading ? 12 : 8)
        .padding(.trailing, leading ? 8 : 12)
    }
}

/// The island's colours, and the menu's: the same rows show in both.
struct Palette {
    var text, detail, dim, faint, track, button: Color

    static let island = Palette(text: .white, detail: .white.opacity(0.72), dim: .white.opacity(0.6),
                                faint: .white.opacity(0.5), track: .white.opacity(0.18), button: .white.opacity(0.75))
    static let menu = Palette(text: .primary, detail: .secondary, dim: .secondary,
                              faint: Color(nsColor: .tertiaryLabelColor), track: .primary.opacity(0.12), button: .secondary)
}

/// One row of the menu bar menu. Each is its own menu item, so macOS scrolls a menu taller than the screen.
enum MenuPart {
    case compact(String), more(Int), pastHeader, past(RecentRow)
}

struct IslandView: View {
    @ObservedObject var store: Store
    let metrics: IslandMetrics
    /// A row for the menu bar menu instead of the island.
    var part: MenuPart?
    private var inMenu: Bool { part != nil }
    private var palette: Palette { inMenu ? .menu : .island }

    private var expanded: Bool {
        store.isHovering || store.shown.contains { $0.state == .failed }
    }

    var body: some View {
        if let part { menuRow(part) } else { island }
    }

    /// Live while the menu is open: a job row looks its job up again on every change.
    private func menuRow(_ part: MenuPart) -> some View {
        Group {
            switch part {
            case .compact(let id): if let job = store.shown.first(where: { $0.id == id }) { compactRow(job) }
            case .more(let count):
                Text("+\(count) more").font(.system(size: 11.5)).foregroundColor(palette.faint).frame(height: 22)
            case .pastHeader:
                HStack {
                    Text("Recently completed").font(.system(size: 11, weight: .semibold)).foregroundColor(palette.faint)
                    Spacer()
                    // The open menu is rebuilt without these rows once they're gone.
                    Button("Clear") { DispatchQueue.main.async { store.clearPastJobs() } }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(palette.button)
                }
                .frame(height: 22, alignment: .bottom)
            case .past(let row): recentRow(row).frame(height: 26)
            }
        }
        .foregroundColor(palette.text)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 2)
        .frame(width: 400)
    }

    private var island: some View {
        VStack(spacing: 0) {
            Group {
                if expanded { expandedContent } else { collapsedContent }
            }
            .opacity(store.islandContent)
            .frame(width: expanded ? metrics.expandedWidth
                       : metrics.startWidth + (metrics.collapsedWidth - metrics.startWidth) * store.islandGrowth,
                   alignment: .top)
            .background(Color.black)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: expanded ? 22 : 12,
                                              bottomTrailingRadius: expanded ? 22 : 12))
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .foregroundColor(.white)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: expanded)
    }

    private func tint(_ job: Job) -> Color {
        switch job.state {
        case .succeeded: return job.isRender ? .blue : .green
        case .failed: return .red
        case .paused, .cancelled: return .orange
        default:
            if isSilent(job) || job.errors > 0 || store.slowCard(job) != nil { return .orange }
            return job.phase == "verify" ? .cyan : .blue
        }
    }

    /// Nothing at all has moved for a while: orange, and "No update for…".
    private func isSilent(_ job: Job) -> Bool {
        Quiet.isStuck(job, among: store.shown, after: Store.silentAfter, now: store.now)
    }

    /// Quiet while other jobs move: waiting for one of Silverstack's slots, not stuck.
    private func isWaitingForSlot(_ job: Job) -> Bool {
        Quiet.isWaitingForSlot(job, among: store.shown, after: Store.silentAfter, now: store.now)
    }

    @ViewBuilder private var collapsedContent: some View {
        if let job = store.primary ?? store.lastPrimary {
            let texts = notchTexts(job), color = job.state == .running ? Color.white : tint(job)
            HStack(spacing: 0) {
                NotchSide(items: metrics.left, texts: texts, color: color, leading: true) { ring(job, size: 20) }
                    .frame(width: metrics.leftWidth, alignment: .leading)
                Color.clear.frame(width: metrics.gap)
                NotchSide(items: metrics.right, texts: texts, color: color, leading: false) { ring(job, size: 20) }
                    .frame(width: metrics.rightWidth, alignment: .trailing)
            }
            .frame(height: metrics.height)
        }
    }

    private func notchTexts(_ job: Job) -> [NotchItem: String] {
        let count = store.shown.filter { !$0.state.isFinished }.count
        var texts: [NotchItem: String] = [.percent: shortStatus(job), .jobCount: "\(count) job\(count == 1 ? "" : "s")"]
        if job.state == .running {
            // Only the followed job's kind: two speeds don't fit beside the notch.
            texts[.speed] = CombinedSpeed.text(for: store.shown, following: job, readouts: store.readouts,
                                               mode: Preferences.shared.speedMode, both: false)
            texts[.remaining] = LongestRemaining.text(for: store.shown, following: job, readouts: store.readouts)
        }
        return texts
    }

    private func shortStatus(_ job: Job) -> String {
        switch job.state {
        case .succeeded: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        case .paused: return "Paused"
        case _ where job.isWaiting: return "Queued"
        default: return job.fraction.map { "\(Format.percent($0))%" } ?? "…"
        }
    }

    private func ring(_ job: Job, size: CGFloat) -> some View {
        ZStack {
            Circle().stroke(palette.track, lineWidth: 3)
            Circle()
                .trim(from: 0, to: CGFloat(job.fraction ?? 0))
                .stroke(tint(job), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if job.state == .succeeded {
                Image(systemName: "checkmark").font(.system(size: size * 0.45, weight: .bold)).foregroundColor(.green)
            }
            if job.state == .failed {
                Image(systemName: "exclamationmark").font(.system(size: size * 0.5, weight: .bold)).foregroundColor(.red)
            }
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder private var jobList: some View {
        let listed = store.listed
        if !listed.compact.isEmpty || listed.more > 0 {
            VStack(alignment: .leading, spacing: 0) {
                if !store.failed.isEmpty {
                    HStack {
                        Spacer()
                        Button("Clear Failed Jobs") { store.clearFailedJobs() }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(palette.button)
                    }
                    .frame(height: 26)
                }
                ForEach(listed.compact) { compactRow($0) }
                if listed.more > 0 {
                    Text("+\(listed.more) more").font(.system(size: 11.5)).foregroundColor(palette.faint)
                        .frame(height: 22, alignment: .leading)
                }
            }
        }
    }

    /// A job under way: its names on one line, then its bar, percentage and time left on the next.
    /// Queued and finished jobs keep one line: name, a thin bar, then "waiting" or how it ended.
    @ViewBuilder private func compactRow(_ job: Job) -> some View {
        if job.showsProgressLine {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    jobNames(job)
                    kindTag(job, size: 11)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    progressBar(job)
                    detailText(job).frame(width: 150, alignment: .trailing)
                }
            }
            .frame(height: IslandMetrics.twoLineRowHeight)
        } else {
            HStack(spacing: 8) {
                jobNames(job)
                kindTag(job, size: 11)
                Spacer(minLength: 6)
                progressBar(job).frame(width: 50)
                detailText(job).frame(width: 96, alignment: .trailing)
            }
            .frame(height: IslandMetrics.rowHeight)
        }
    }

    /// A verify's card and disk each keep part of their name when the row is short of room.
    private func jobNames(_ job: Job) -> some View {
        HStack(spacing: 4) {
            if let disk = job.verifyDisk, let card = job.info?.title {
                Text(card).lineLimit(1).truncationMode(.middle)
                Text("→").foregroundColor(palette.faint)
                Text(disk).lineLimit(1).truncationMode(.middle)
            } else {
                Text(job.lineTitle).lineLimit(1).truncationMode(.middle)
            }
        }
        .font(.system(size: 12.5, weight: .medium))
    }

    private func progressBar(_ job: Job) -> some View {
        Capsule().fill(palette.track)
            .overlay(alignment: .leading) {
                GeometryReader { bar in
                    Capsule().fill(tint(job)).frame(width: bar.size.width * CGFloat(job.isWaiting ? 0 : job.fraction ?? 0))
                }
            }
            .frame(height: 4)
    }

    private func detailText(_ job: Job) -> some View {
        Text(compactDetail(job)).font(.system(size: 11.5).monospacedDigit())
            .foregroundColor(job.state == .failed ? .red : job.isWaiting ? palette.dim : palette.detail)
            .lineLimit(1)
    }

    private func compactDetail(_ job: Job) -> String {
        if job.isWaiting { return "waiting" }
        guard job.state == .running, let fraction = job.fraction else { return shortStatus(job) }
        if isWaitingForSlot(job) { return "\(Format.percent(fraction))% · waiting" }
        let readout = store.readouts[job.id]
        // A render shows its FPS: Silverstack's for its transcodes, the measured one for Resolve.
        let fps = job.isRender ? job.shownSpeed(readout) : nil
        return ["\(Format.percent(fraction))%", fps, readout?.remaining].compactMap { $0 }.joined(separator: " · ")
    }

    private var expandedContent: some View {
        VStack(spacing: 8) {
            jobList
            if store.isHovering {
                if let problem = store.logProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .medium)).foregroundColor(.orange)
                        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                }
                let room = metrics.expanded(store), overflow = room.height - metrics.maxHeight
                if overflow > 0 {
                    ScrollView { VStack(spacing: 8) { pastAndVolumes } }
                        .frame(height: max(room.lists - overflow, 60))
                } else {
                    pastAndVolumes
                }
                controls
            }
        }
        .padding(.top, metrics.height + 8)
        .padding(.bottom, 12)
        .padding(.horizontal, 18)
    }

    @ViewBuilder private var pastAndVolumes: some View {
        if !store.recent.isEmpty { recentList }
        if Preferences.shared.showVolumes && !store.volumes.isEmpty { volumeList }
    }

    private var volumeList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Mounted volumes")
                Spacer()
                let hidden = store.volumes.count - store.visibleVolumes.count
                if hidden > 0 && !store.isEditingVolumes { Text("\(hidden) hidden") }
                Button(store.isEditingVolumes ? "Done" : "Edit") { store.isEditingVolumes.toggle() }
                    .buttonStyle(.plain)
                    .foregroundColor(.white.opacity(0.85))
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.white.opacity(0.5))
            .frame(height: 18, alignment: .top)
            ForEach(store.listedVolumes) { volumeRow($0).frame(height: 26) }
        }
    }

    private func volumeRow(_ volume: VolumeStatus) -> some View {
        let isHidden = store.hiddenVolumes.contains(volume.key)
        return HStack(spacing: 8) {
            HStack(spacing: 3) {
                tick(.green, shown: volume.ingested)
                tick(.blue, shown: volume.transcoded)
            }
            Text(volume.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if store.isEditingVolumes {
                Button(isHidden ? "Show" : "Hide") { store.toggleHidden(volume) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
            } else {
                Text("\(Format.bytes(volume.freeBytes)) free").font(.system(size: 11.5).monospacedDigit())
                    .foregroundColor(.white.opacity(0.6)).lineLimit(1).fixedSize()
            }
        }
        .opacity(isHidden ? 0.45 : 1)
    }

    /// Keeps its slot when not shown, so volume names line up.
    private func tick(_ color: Color, shown: Bool) -> some View {
        Image(systemName: "checkmark.circle")
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(color)
            .frame(width: 16)
            .opacity(shown ? 1 : 0)
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Button("Settings…") { SettingsWindow.show(store: store) }
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(.white.opacity(0.75))
        .frame(height: 26)
    }

    private var recentList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Recently completed").foregroundColor(palette.faint)
                Spacer()
                Button("Clear") { store.clearPastJobs() }
                    .buttonStyle(.plain)
                    .foregroundColor(palette.button)
            }
            .font(.system(size: 11, weight: .semibold))
            .frame(height: 18, alignment: .top)
            ForEach(store.recent) { recentRow($0).frame(height: 26) }
        }
    }

    private func recentRow(_ row: RecentRow) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                if row.jobs[0].state == .failed || row.jobs[0].state == .cancelled {
                    Image(systemName: recentIcon(row.jobs[0]))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(tint(row.jobs[0]))
                        .frame(width: 16)
                    tick(.blue, shown: false)
                } else {
                    tick(.green, shown: row.hasGreenTick)
                    tick(.blue, shown: row.hasBlueTick)
                }
            }
            Text(row.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(recentDetail(row)).font(.system(size: 11.5).monospacedDigit())
                .foregroundColor(palette.dim).lineLimit(1).fixedSize()
        }
    }

    private func recentIcon(_ job: Job) -> String {
        switch job.state {
        case .failed: return "xmark.circle.fill"
        default: return "stop.circle.fill"
        }
    }

    private func recentDetail(_ row: RecentRow) -> String {
        let job = row.jobs[0]
        var parts = [row.hasGreenTick && row.hasBlueTick ? "Offload + Transcode" : job.kindLabel]
        if job.state == .failed { parts.append("Failed") }
        if job.state == .cancelled { parts.append("Stopped") }
        let sized = row.offload ?? job
        if job.state == .succeeded, let info = sized.info {
            parts.append(sized.showsBytes ? Format.bytes(info.totalBytes)
                         : sized.kind == "Resolve" ? "\(info.totalTasks) frames" : "\(info.totalTasks) files")
        }
        if let ended = job.endedAt { parts.append(Format.ago(store.now.timeIntervalSince(ended))) }
        return parts.joined(separator: " · ")
    }

    /// Copy, Verify, Transcode or Upload, beside the card name, then "slow" in orange while a card
    /// copies under its minimum (only with the slow copy warning on).
    private func kindTag(_ job: Job, size: CGFloat) -> some View {
        HStack(spacing: 4) {
            Text(job.kindTag).foregroundColor(palette.faint)
            if store.slowCard(job) != nil { Text("slow").foregroundColor(.orange) }
        }
        .font(.system(size: size, weight: .medium)).lineLimit(1).fixedSize()
    }

}

/// Takes a click straight away, as this window never becomes key.
final class IslandHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Stays above fullscreen apps and never takes focus away from Silverstack.
final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let store = Store()
    private let prefs = Preferences.shared
    private var prefsUpdates: Any?
    private var panel: IslandPanel!
    private var statusItem: NSStatusItem!
    private var metrics = IslandMetrics(notchWidth: 190, height: 37)
    private var refresh: Any?
    private var hoverTimer: Timer?
    /// When the pointer arrived on the closed island, for the delay before it opens.
    private var hoverSince: Date?
    private let menu = NSMenu()
    private static let idleIcon = NSImage(systemSymbolName: "externaldrive.badge.checkmark",
                                          accessibilityDescription: "DIT Monitor")

    func applicationDidFinishLaunching(_ notification: Notification) {
        metrics = Self.measure(Self.screen)
        setUpMainMenu()
        setUpMenu()
        panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.contentView = IslandHostingView(rootView: IslandView(store: store, metrics: metrics))

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        refresh = store.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                self?.layoutPanel()
                self?.updateStatusItem()
                self?.refreshOpenMenu()
            }
        }
        prefsUpdates = prefs.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.statusItem.isVisible = self.prefs.showMenuBar
                if self.metrics.left != self.prefs.notchLeft || self.metrics.right != self.prefs.notchRight { self.screensChanged() }
                self.layoutPanel()
                self.updateStatusItem()
            }
        }
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        Updater.shared.start()
        store.start()
        layoutPanel()
        // Reads the cursor directly: a panel that never activates doesn't reliably get hover events.
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }
        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            SettingsWindow.show(store: store)
        }
    }

    /// Opening the app again from Finder is the way back in when its icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.show(store: store)
        return false
    }

    /// Shows banners even while the Settings window has the app in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// The notched display if there is one, otherwise the display with the menu bar.
    private static var screen: NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens[0]
    }

    private static func measure(_ screen: NSScreen) -> IslandMetrics {
        let prefs = Preferences.shared
        var metrics: IslandMetrics
        if screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            metrics = IslandMetrics(notchWidth: screen.frame.width - left.width - right.width,
                                    height: screen.safeAreaInsets.top, left: prefs.notchLeft, right: prefs.notchRight)
        } else {
            metrics = IslandMetrics(notchWidth: 110, height: NSStatusBar.system.thickness + 6, hasNotch: false,
                                    left: prefs.notchLeft, right: prefs.notchRight)
        }
        metrics.maxHeight = screen.frame.height - 40
        return metrics
    }

    @objc private func screensChanged() {
        metrics = Self.measure(Self.screen)
        panel.contentView = IslandHostingView(rootView: IslandView(store: store, metrics: metrics))
        layoutPanel()
    }

    private func updateHover() {
        guard prefs.showIsland else {
            if store.isHovering { store.isHovering = false }
            return
        }
        // While hidden the notch itself is the target, so the island can be opened between
        // jobs without menu bar items beside it setting it off. Grown slightly because the
        // cursor can rest on the very top edge of the screen.
        let target = panel.isVisible ? panel.frame : notchFrame
        let pointer = target.insetBy(dx: 0, dy: -2).contains(NSEvent.mouseLocation)
        if !pointer { hoverSince = nil } else if hoverSince == nil { hoverSince = Date() }
        // Opening waits until the pointer has rested there for the delay set in Settings; closing doesn't.
        let inside = pointer && (store.isHovering || Date().timeIntervalSince(hoverSince ?? Date()) >= prefs.hoverDelay)
        if inside && !store.isHovering { store.refreshVolumes() }
        if inside != store.isHovering { store.isHovering = inside }
        if !inside && store.isEditingVolumes { store.isEditingVolumes = false }
    }

    private var notchFrame: NSRect {
        topCentered(NSSize(width: metrics.notchWidth, height: metrics.height))
    }

    private func topCentered(_ size: NSSize) -> NSRect {
        let screen = Self.screen.frame
        return NSRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height,
                      width: size.width, height: size.height)
    }

    /// Sized to the island so the rest of the menu bar stays clickable.
    private func layoutPanel() {
        let jobs = store.shown
        if store.primary != nil {
            // A job turned up while the island was open from hovering: it now closes the slow way.
            islandOpenedByHover = false
        }
        guard prefs.showIsland, !jobs.isEmpty || store.isHovering else { return fadeIsland(in: false) }
        let expanded = store.isHovering || jobs.contains { $0.state == .failed }
        let size = expanded
            ? NSSize(width: metrics.expandedWidth, height: min(metrics.expanded(store).height, metrics.maxHeight))
            : NSSize(width: metrics.collapsedWidth, height: metrics.height)
        let frame = topCentered(size)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        fadeIsland(in: true)
        // Hovering mid-reveal finishes it at once, so the opened island is never blank.
        if store.isHovering && (store.islandGrowth < 1 || store.islandContent < 1) {
            islandRuns += 1
            panel.alphaValue = 1
            withAnimation(.easeOut(duration: 0.2)) {
                store.islandGrowth = 1
                store.islandContent = 1
            }
        }
    }

    private var islandShown = false
    private var islandRuns = 0
    private var islandOpenedByHover = false

    /// Same timing as the menu bar pill: fades in (0.3 s), grows out of the notch (0.7 s, easing
    /// out), then its contents fade in (0.25 s); the reverse when it goes. Opened by hovering the
    /// notch, it shows straight away.
    private func fadeIsland(in show: Bool) {
        guard show != islandShown else { return }
        islandShown = show
        islandRuns += 1
        let run = islandRuns
        func later(_ delay: Double, _ work: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                if self?.islandRuns == run { work() }
            }
        }
        if show {
            if !panel.isVisible {
                let instant = store.isHovering
                islandOpenedByHover = instant
                store.islandGrowth = instant ? 1 : 0
                store.islandContent = instant ? 1 : 0
                panel.alphaValue = instant ? 1 : 0
                panel.orderFrontRegardless()
            }
            let fading = panel.alphaValue < 1, growing = store.islandGrowth < 1
            fadePanel(to: 1)
            later(fading ? 0.3 : 0) {
                withAnimation(Self.widening) { self.store.islandGrowth = 1 }
                later(growing ? 0.7 : 0) { withAnimation(.easeIn(duration: 0.25)) { self.store.islandContent = 1 } }
            }
        } else if islandOpenedByHover {
            // Opened at once by hovering between jobs, so it closes at once too.
            panel.orderOut(nil)
        } else {
            withAnimation(.easeOut(duration: 0.25)) { store.islandContent = 0 }
            later(0.25) {
                withAnimation(Self.widening) { self.store.islandGrowth = 0 }
                later(0.7) {
                    self.fadePanel(to: 0)
                    later(0.3) {
                        self.panel.orderOut(nil)
                    }
                }
            }
        }
    }

    /// The pill's widening curve: cubic ease-out over 0.7 s.
    private static let widening = Animation.timingCurve(0.33, 1, 0.68, 1, duration: 0.7)

    private func fadePanel(to alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            panel.animator().alphaValue = alpha
        }
    }

    /// Shown while Settings or About is open. Without it the windows get no Cmd-W, and the text
    /// fields no Cmd-C, Cmd-V or Cmd-A.
    private func setUpMainMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command,
                  target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            return item
        }
        submenu("DIT Monitor", [
            item("About DIT Monitor", #selector(showAbout), "", target: self),
            item("Settings…", #selector(showSettings), ",", target: self),
            .separator(),
            item("Hide DIT Monitor", #selector(NSApplication.hide), "h"),
            item("Quit DIT Monitor", #selector(NSApplication.terminate), "q"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut), "x"),
            item("Copy", #selector(NSText.copy), "c"),
            item("Paste", #selector(NSText.paste), "v"),
            item("Select All", #selector(NSText.selectAll), "a"),
        ])
        submenu("Window", [
            item("Close", #selector(NSWindow.performClose), "w"),
            item("Minimize", #selector(NSWindow.performMiniaturize), "m"),
        ])
        NSApp.mainMenu = main
    }

    private func setUpMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        pill = MenuBarPill(item: statusItem, idleIcon: Self.idleIcon)
        statusItem.autosaveName = "BackupMonitor"
        statusItem.isVisible = prefs.showMenuBar
        updateStatusItem()
        menu.delegate = self
        statusItem.menu = menu
    }

    private var menuIsOpen = false
    /// What the open menu was built from, so it is built again when that changes.
    private var menuContents = ""

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        store.refreshVolumes()
    }

    func menuDidClose(_ menu: NSMenu) { menuIsOpen = false }

    /// A job row keeps its height after its job has gone, leaving a blank space, so the open menu
    /// is built again whenever its rows change: a job finishing, starting or moving to past jobs.
    /// Items themselves can come and go while it is open; the menu takes their size.
    private func refreshOpenMenu() {
        guard menuIsOpen else { return }
        guard menuContentsKey == menuContents else { return menuNeedsUpdate(menu) }
        // Same volumes: only their free space may have changed, set in place without a rebuild.
        for volume in store.visibleVolumes {
            if let item = volumeItems[volume.path], item.attributedTitle != volumeTitle(volume) {
                item.attributedTitle = volumeTitle(volume)
            }
        }
    }

    private var volumeItems: [String: NSMenuItem] = [:]

    private var menuContentsKey: String {
        let listed = store.listed
        // A job that starts or stops showing its progress line changes its row's height.
        return [listed.compact.map { $0.id + ($0.showsProgressLine ? "+" : "") }.joined(separator: ","), store.failed.map(\.id).joined(separator: ","),
                "\(listed.more)", store.recent.map(\.id).joined(separator: ","),
                prefs.showVolumes ? store.visibleVolumes.map(\.key).joined(separator: ",") : "-",
                store.logProblem ?? "", Updater.shared.available?.version ?? ""].joined(separator: "|")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menuContents = menuContentsKey
        volumeItems = [:]
        menu.removeAllItems()
        if let update = Updater.shared.available {
            let updater = Updater.shared
            let title = updater.installing ? "Installing DIT Monitor \(update.version)…"
                : updater.canInstall ? "Install DIT Monitor \(update.version) and Relaunch" : "Download DIT Monitor \(update.version)…"
            let item = menu.addItem(withTitle: title, action: updater.installing ? nil : #selector(downloadUpdate), keyEquivalent: "")
            item.target = self
            menu.addItem(.separator())
        }
        if let problem = store.logProblem {
            let warning = menu.addItem(withTitle: problem, action: nil, keyEquivalent: "")
            warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")
            warning.isEnabled = false
            menu.addItem(.separator())
        }
        // The island's job rows, live while the menu is open. Jobs starting meanwhile show at the next opening.
        let listed = store.listed, past = store.recent
        var parts: [MenuPart] = listed.compact.map { .compact($0.id) }
        if listed.more > 0 { parts.append(.more(listed.more)) }
        if !past.isEmpty { parts += [.pastHeader] + past.map { .past($0) } }
        for part in parts {
            let row = NSHostingView(rootView: IslandView(store: store, metrics: metrics, part: part))
            row.frame.size = row.fittingSize
            let item = NSMenuItem()
            item.view = row
            menu.addItem(item)
        }
        if !store.failed.isEmpty {
            menu.addItem(withTitle: "Clear Failed Jobs", action: #selector(clearFailedJobs), keyEquivalent: "").target = self
        }
        if !parts.isEmpty { menu.addItem(.separator()) }
        if prefs.showVolumes {
            let header = menu.addItem(withTitle: "Mounted Volumes", action: nil, keyEquivalent: "")
            header.isEnabled = false
            if store.visibleVolumes.isEmpty {
                menu.addItem(withTitle: "No volumes to show", action: nil, keyEquivalent: "").isEnabled = false
            }
            for volume in store.visibleVolumes {
                let item = item(for: volume)
                volumeItems[volume.path] = item
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        // The phones' master switch, for turning them quiet when back at the cart.
        if !PhoneCenter.shared.phones.isEmpty {
            let phone = menu.addItem(withTitle: "Phone notifications", action: #selector(toggleSendToPhone), keyEquivalent: "")
            phone.target = self
            phone.state = PhoneCenter.shared.sending ? .on : .off
        }
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "About DIT Monitor", action: #selector(showAbout), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Quit DIT Monitor", action: #selector(quit), keyEquivalent: "q").target = self
    }

    // Own selector: macOS 26 adds an xmark icon to items calling terminate(_:).
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func clearFailedJobs() { store.clearFailedJobs() }

    @objc private func toggleSendToPhone() { PhoneCenter.shared.sending.toggle() }

    private func item(for volume: VolumeStatus) -> NSMenuItem {
        let item = NSMenuItem(title: volume.name, action: #selector(reveal), keyEquivalent: "")
        item.target = self
        item.representedObject = volume.path
        item.image = Self.ticks(ingested: volume.ingested, transcoded: volume.transcoded)
        item.attributedTitle = volumeTitle(volume)
        if volume.transcoded {
            item.toolTip = "Ingest and transcoding complete"
        } else if volume.ingested {
            item.toolTip = "Ingest complete"
        }
        return item
    }

    private func volumeTitle(_ volume: VolumeStatus) -> NSAttributedString {
        let title = NSMutableAttributedString(string: volume.name, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        title.append(NSAttributedString(string: "   \(Format.bytes(volume.freeBytes)) free", attributes: [
            .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return title
    }

    /// Two fixed slots, so names line up whichever ticks a volume has.
    private static func ticks(ingested: Bool, transcoded: Bool) -> NSImage {
        let slot: CGFloat = 18
        return NSImage(size: NSSize(width: slot * 2, height: slot), flipped: false) { _ in
            for (index, color) in [(0, NSColor.systemGreen), (1, NSColor.systemBlue)] {
                guard index == 0 ? ingested : transcoded else { continue }
                let shape = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                let tint = NSImage.SymbolConfiguration(paletteColors: [color])
                let symbol = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)?
                    .withSymbolConfiguration(shape.applying(tint))
                symbol?.draw(in: NSRect(x: CGFloat(index) * slot + 1, y: 1, width: slot - 2, height: slot - 2))
            }
            return true
        }
    }

    @objc private func reveal(_ item: NSMenuItem) {
        guard let path = item.representedObject as? String else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc private func showSettings() { SettingsWindow.show(store: store) }

    @objc private func showAbout() { About.show() }

    /// Installs in place where it can, otherwise opens the download.
    @objc private func downloadUpdate() { Updater.shared.install() }

    /// The drive icon between jobs, the chosen readouts while one runs.
    private var pill: MenuBarPill!
    private var followedJob: String?
    private var greenUntil: Date?

    /// The drive icon between jobs; the pill and the chosen readouts while one runs.
    private func updateStatusItem() {
        guard statusItem != nil else { return }
        let jobs = MenuBarStatus.ordered(store.shown, first: prefs.menuBarFirst), now = Date()
        let options = prefs.menuBarOptions.subtracting(dropped)
        let active = MenuBarStatus.active(jobs)
        let failed = jobs.contains { $0.state == .failed }
        // Two seconds of green when the job the menu bar followed was the last one and it succeeded.
        if let id = followedJob, active == nil, !failed, !jobs.contains(where: { !$0.state.isFinished }),
           (jobs + store.recentJobs).first(where: { $0.id == id })?.state == .succeeded {
            greenUntil = now.addingTimeInterval(2)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.05) { [weak self] in self?.updateStatusItem() }
        }
        followedJob = active?.id
        let green = (greenUntil ?? .distantPast) > now && active == nil
        let hasText = !options.subtracting(.wheel).isEmpty
        // A failure turns the pill red but keeps the running job's figures; "Failed" only when nothing else runs.
        let figures = MenuBarStatus.text(for: jobs, options: options, readouts: store.readouts,
                                         speedMode: prefs.speedMode, order: prefs.menuBarOrder)
        let text = !hasText ? "" : green ? "Done" : failed && figures.isEmpty ? "Failed" : figures
        let tone = MenuBarStatus.tone(for: jobs, slow: !store.slow.isEmpty, green: green, quietAfter: Store.silentAfter, now: now)
        let busy = active != nil || failed || green
        // With no readouts chosen, or none that fit, the drive icon itself takes the colour.
        pill.iconTint = !busy ? nil : [.orange: NSColor.systemOrange, .red: .systemRed, .green: .systemGreen][tone]
        pill.update(open: busy && !options.isEmpty, text: text,
                    fraction: green ? 1 : active?.fraction, wheel: options.contains(.wheel), tone: tone)
        statusItem.button?.setAccessibilityLabel(text.isEmpty ? "DIT Monitor" : "DIT Monitor, \(text)")
        if !busy {
            dropped = []
        } else if prefs.showMenuBar && pill.isSettled && !options.isEmpty && itemIsHidden,
                  let next = Self.dropOrder.first(where: { options.contains($0) }) {
            dropped.insert(next)
            DispatchQueue.main.async { [weak self] in self?.updateStatusItem() }
        }
    }

    /// Readouts left out, for this job only, because the pill didn't fit beside the notch.
    private var dropped: MenuBarOptions = []
    private static let dropOrder: [MenuBarOptions] = [.jobCount, .wheel, .percent, .speed, .remaining]

    /// Behind the notch, or pushed off every screen when the menu bar is full.
    private var itemIsHidden: Bool {
        guard let frame = statusItem.button?.window?.frame else { return false }
        let middle = NSPoint(x: frame.midX, y: frame.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(middle) }) else { return true }
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return false }
        let notchStart = screen.frame.minX + left.width, notchEnd = screen.frame.maxX - right.width
        return frame.minX < notchEnd && frame.maxX > notchStart
    }
}
