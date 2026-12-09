import CryptoKit
import Foundation

var failures = 0

func check<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected {
        failures += 1
        print("FAIL \(label): got \(actual), expected \(expected)")
    }
}

let url = "x-coredata://STORE-1/CopyJob/p196"
func stamp(_ second: Int) -> String { String(format: "2026-11-02 09:32:%02d.000+0000", second) }
func state(_ second: Int, _ from: String, _ to: String, _ job: String = url) -> String {
    "I \(stamp(second)) <JBSTE> [1] state transition: \(job) com.pomfort.workState.\(from) -> com.pomfort.workState.\(to)"
}
func started(_ tracker: Tracker, id: String = "Z2z.dij", job: String = url) {
    tracker.ingest("I \(stamp(0)) <WorkflowScheduling> [1] scheduling for workflow `MAVIC Workflow` with: WorkflowConfig(x)")
    tracker.ingest("I \(stamp(0)) <WorkflowScheduling> [1] scheduled job(s) for workflow: [\"\(id)\"]")
    tracker.ingest("I \(stamp(1)) <JBX:\(id)> [1] tasks will be executed in the following buckets:")
    tracker.ingest("a.MP4 | b.LRF")
    tracker.ingest(state(1, "scheduled", "started", job))
}
func info(done: Double = 0, doneTasks: Int = 0) -> JobInfo {
    var info = JobInfo(title: "REEL")
    info.add(name: "a.MP4", size: 90, isDone: false)
    info.add(name: "b.LRF", size: 10, isDone: false)
    info.alreadyDoneBytes = done
    info.alreadyDoneTasks = doneTasks
    return info
}

// A job's identity, kind and database row come from the state transition.
var tracker = Tracker()
started(tracker)
check(tracker.jobs.count, 1, "job started")
check(tracker.jobs[0].id, "Z2z.dij", "job id from the bucket line")
check(tracker.jobs[0].kindLabel, "Offload", "copy job label")
check(tracker.jobs[0].title, "MAVIC Workflow", "title before database lookup")
check(tracker.jobs[0].databaseKey?.row, 196, "database row")
check(tracker.jobs[0].databaseKey?.store, "STORE-1", "database store")
check(tracker.jobs[0].fraction, nil, "no percentage without a real total")

// Progress is weighted by size and speed text is cleaned up.
tracker.setInfo(info(), forJob: "Z2z.dij")
tracker.ingest("I \(stamp(2)) <JBX:Z2z.dij> [1] MSG: CopyTaskExecution <a.MP4> [info ] copy [prog ] 7%")
tracker.ingest("I \(stamp(3)) <JBX:Z2z.dij> [1] MSG: CopyTaskExecution <a.MP4> [prog ] 50% [spd  ] 466.6 MB (466,604,119.02 bytes)/s")
check(tracker.jobs[0].fraction, 0.45, "half of the 90 byte file")
check(tracker.jobs[0].phase, "copy", "phase")
check(tracker.jobs[0].speed, "466.6 MB/s", "speed")
check(tracker.jobs[0].currentFile, "a.MP4", "current file")
tracker.ingest("I \(stamp(4)) <Z2z.dij.bN9> [1] FIN: CopyTaskExecution <a.MP4> fileToolResult([copiedSize: 90])")
check(tracker.jobs[0].fraction, 0.9, "finished file counts in full")
check(tracker.jobs[0].doneTasks, 1, "finished task count")
check(tracker.jobs[0].active.isEmpty, true, "finished file no longer in flight")

// Only an explicit success counts as complete.
tracker.ingest("I \(stamp(5)) <Z2z.dij.xyz> [1] FIN: CopyTaskExecution <b.LRF> fileToolResult([copiedSize: 10])")
tracker.ingest(state(5, "started", "execCompl"))
check(tracker.jobs[0].state, .finishing, "all tasks done is not success yet")
tracker.ingest(state(6, "execCompl", "finishedSuccessfully"))
check(tracker.jobs[0].state, .succeeded, "success")
check(tracker.jobs[0].fraction, 1, "success is 100%")

// Failures keep their error text, and only a failed job survives ordinary pruning.
tracker = Tracker()
started(tracker)
tracker.ingest(#"E \#(stamp(2)) <JBX:Z2z.dij> [1] ERR: CopyTaskExecution <a.MP4> Error Domain=com.pomfort.silverstack.error.copy Code=108 "The source file "a.MP4" can not be opened." UserInfo={NSFilePath=/x}"#)
tracker.ingest(state(3, "started", "finishedUnsuccessfully"))
check(tracker.jobs[0].state, .failed, "failure")
check(tracker.jobs[0].errors, 1, "error count")
check(tracker.jobs[0].lastError, #"The source file "a.MP4" can not be opened."#, "error text keeps inner quotes")
tracker.prune(now: Date(), finishedFor: 8)
check(tracker.jobs.count, 1, "failed job stays until dismissed")
tracker.dismiss("Z2z.dij")
check(tracker.jobs.isEmpty, true, "dismissed")

tracker = Tracker()
started(tracker)
tracker.ingest(state(2, "started", "aborted"))
check(tracker.jobs[0].state, .cancelled, "cancelled")
tracker.prune(now: Date(), finishedFor: 8)
check(tracker.jobs.isEmpty, true, "cancelled job clears itself")

// A retried job restarts on the same row, and work from the earlier attempt stays counted.
tracker = Tracker()
started(tracker)
tracker.ingest(state(2, "started", "finishedUnsuccessfully"))
tracker.ingest(state(3, "finishedUnsuccessfully", "scheduled"))
started(tracker, id: "abc.def")
check(tracker.jobs.count, 1, "retry replaces the failed entry")
tracker.setInfo(info(done: 90, doneTasks: 1), forJob: "abc.def")
check(tracker.jobs[0].fraction, 0.9, "retry starts from earlier work")
tracker.ingest("I \(stamp(4)) <abc.def.xyz> [1] FIN: CopyTaskExecution <b.LRF> fileToolResult([copiedSize: 10])")
check(tracker.jobs[0].fraction, 1, "retry completes")

// Files finished before the sizes loaded must not be counted twice.
tracker = Tracker()
started(tracker)
tracker.ingest("I \(stamp(2)) <Z2z.dij.xyz> [1] FIN: CopyTaskExecution <a.MP4> fileToolResult([copiedSize: 90])")
tracker.setInfo(info(done: 90, doneTasks: 1), forJob: "Z2z.dij")
check(tracker.jobs[0].fraction, 0.9, "late lookup does not double count")

// Transcodes have no byte sizes, so they fall back to counting tasks.
tracker = Tracker()
started(tracker, job: "x-coredata://STORE-1/RenderJob/p195")
check(tracker.jobs[0].kindLabel, "Transcode", "render label")
tracker.setInfo(JobInfo(title: "R", totalTasks: 4), forJob: "Z2z.dij")
tracker.ingest("I \(stamp(2)) <JBX:Z2z.dij> [1] MSG: RenderTaskExecution <a.MP4> [prog ] 50% [spd  ] 216 FPS")
check(tracker.jobs[0].fraction, 0.125, "half of one of four tasks")
check(tracker.jobs[0].speed, "216 FPS", "render speed")

// Clips logged without their extension still count by size, as seen on Venice verifies.
tracker = Tracker()
started(tracker, job: "x-coredata://STORE-1/VerifyJob/p143")
var clips = JobInfo(title: "R")
clips.add(name: "D012C086_261030DU.MXF", size: 90, isDone: false)
clips.add(name: "D012C086_261030DUM01.XML", size: 10, isDone: false)
tracker.setInfo(clips, forJob: "Z2z.dij")
tracker.ingest("I \(stamp(2)) <Z2z.dij.xyz> [1] FIN: VerifyTaskExecution <D012C086_261030DU> regularFile(x)")
check(tracker.jobs[0].fraction, 0.9, "clip matched without extension")

// Files sharing a name across card folders add up to the right total.
tracker = Tracker()
started(tracker)
var repeated = JobInfo(title: "R")
repeated.add(name: "A.MP4", size: 30, isDone: false)
repeated.add(name: "A.MP4", size: 70, isDone: false)
tracker.setInfo(repeated, forJob: "Z2z.dij")
tracker.ingest("I \(stamp(2)) <Z2z.dij.xyz> [1] FIN: CopyTaskExecution <A.MP4> fileToolResult(x)")
tracker.ingest("I \(stamp(3)) <Z2z.dij.abc> [1] FIN: CopyTaskExecution <A.MP4> fileToolResult(x)")
check(tracker.jobs[0].fraction, 1, "repeated names reach 100%")

// A progress line logged after its file's FIN must not count the file twice.
tracker = Tracker()
started(tracker)
tracker.setInfo(info(), forJob: "Z2z.dij")
tracker.ingest("I \(stamp(2)) <Z2z.dij.xyz> [1] FIN: CopyTaskExecution <a.MP4> fileToolResult(x)")
tracker.ingest("I \(stamp(2)) <JBX:Z2z.dij> [1] MSG: CopyTaskExecution <a.MP4> [prog ] 99% [spd  ] 1 MB (1 bytes)/s")
check(tracker.jobs[0].fraction, 0.9, "late progress line ignored")

// Finished jobs go to the recent list, newest first, and a retry takes the job back out.
tracker = Tracker()
started(tracker)
tracker.ingest(state(2, "started", "finishedUnsuccessfully"))
check(tracker.recent.map(\.state), [.failed], "failure is recorded")
tracker.ingest(state(3, "finishedUnsuccessfully", "scheduled"))
started(tracker, id: "abc.def")
check(tracker.recent.isEmpty, true, "retry leaves the recent list")
tracker.setInfo(info(), forJob: "abc.def")
tracker.ingest(state(4, "started", "execCompl"))
tracker.ingest(state(5, "execCompl", "finishedSuccessfully"))
let other = "x-coredata://STORE-1/RenderJob/p200"
started(tracker, id: "new.job", job: other)
tracker.ingest(state(6, "started", "aborted", other))
check(tracker.recent.map(\.state), [.cancelled, .succeeded], "newest first")
check(tracker.recent[1].info?.totalBytes, 100, "keeps the job size")
check(tracker.recent[1].title, "REEL", "keeps the reel name")
tracker.prune(now: Date(), finishedFor: 0)
tracker.clear()
check(tracker.jobs.isEmpty, true, "live list cleared")
check(tracker.recent.count, 2, "recent list outlives the live list")

tracker = Tracker()
for row in 1...20 {
    let job = "x-coredata://STORE-1/CopyJob/p\(row)"
    started(tracker, id: "job.\(row)", job: job)
    tracker.ingest(state(2, "started", "finishedSuccessfully", job))
}
check(tracker.recent.count, 16, "recent list is capped")
check(tracker.recent[0].id, "job.20", "cap keeps the newest")

check(Format.ago(30), "just now", "seconds ago")
check(Format.ago(720), "12m ago", "minutes ago")
check(Format.ago(7200), "2h ago", "hours ago")
check(Format.ago(172800), "2d ago", "days ago")

// Volume ticks. A green tick has to mean every file on this card, exactly as it is now, was
// copied by a successful job, because it reads as safe to format.
func files(_ list: [(String, Double)]) -> AnySequence<(path: String, size: Double)> {
    AnySequence(list.map { (path: $0.0, size: $0.1) })
}
var record = IngestRecord(copied: ["/CLIP/C0012.MP4": 100, "/CLIP/C0012M01.XML": 5, "/THMBNL/C0012T1-1##.JPG": 7])
let card: [(String, Double)] = [("/CLIP/C0012.MP4", 100), ("/CLIP/C0012M01.XML", 5), ("/THMBNL/C0012T01.JPG", 7)]
check(VolumeCheck.isIngested(record, files: files(card)), true, "every file copied")
check(VolumeCheck.isIngested(record, files: files(card + [("/CLIP/C0013.MP4", 50)])), false, "new clip on the card")
check(VolumeCheck.isIngested(record, files: files([("/CLIP/C0012.MP4", 99)] + card.dropFirst())), false, "same name, different size")
check(VolumeCheck.isIngested(record, files: files([("/THMBNL/C0012T01.JPG", 8)] + card.dropLast())), false, "sequence size differs")
check(VolumeCheck.isIngested(record, files: files([])), false, "an empty card has nothing to tick")
check(VolumeCheck.isIngested(IngestRecord(copied: ["/A/C.MP4": 1]), files: files([("/B/C.MP4", 1)])), false, "same file in another folder")
let run = IngestRecord(copied: ["/S/F2-3##.DNG": 30])
check(VolumeCheck.isIngested(run, files: files([("/S/F02.DNG", 10), ("/S/F03.DNG", 20)])), true, "run of files adds up")

let paths = card.map(\.0)
check(VolumeCheck.isTranscoded(record, paths: paths), false, "nothing transcoded")
record.rendered = ["C0012.MP4"]
check(VolumeCheck.isTranscoded(record, paths: paths), true, "every clip transcoded")
check(VolumeCheck.isTranscoded(record, paths: paths + ["/CLIP/C0013.MP4"]), false, "a clip was not transcoded")
record.renderPending = true
check(VolumeCheck.isTranscoded(record, paths: paths), false, "a transcode is still to run")

// A reel's offload and transcode share a recent row, with a tick for each. Failures don't.
func finishedJob(_ id: String, _ kind: String, _ state: JobState, _ title: String) -> Job {
    var job = Job(id: id, url: "", kind: kind, startedAt: Date(), lastActivity: Date())
    job.state = state
    job.info = JobInfo(title: title)
    return job
}
var rows = RecentRow.group([finishedJob("1", "Render", .succeeded, "K002"), finishedJob("2", "Copy", .succeeded, "K003"),
                            finishedJob("3", "Copy", .succeeded, "K002"), finishedJob("4", "Render", .failed, "K003"),
                            finishedJob("5", "Verify", .succeeded, "K002")])
check(rows.map(\.title), ["K002", "K003", "K003", "K002"], "reel rows keep newest first")
check(rows[0].jobs.count, 2, "offload and transcode merged")
check([rows[0].hasGreenTick, rows[0].hasBlueTick], [true, true], "both ticks")
check([rows[1].hasGreenTick, rows[1].hasBlueTick], [true, false], "offload alone is green only")
check(rows[2].hasBlueTick, false, "a failed transcode earns no blue tick")
check(rows[3].jobs.count, 1, "verify keeps its own row")
rows = RecentRow.group([finishedJob("1", "Render", .succeeded, "K005")])
check([rows[0].hasGreenTick, rows[0].hasBlueTick], [false, true], "transcode alone is blue only")

// Hiding goes by disk UUID, so a second card with the same name stays listed.
let cardOne = VolumeStatus(path: "/Volumes/Untitled", name: "Untitled", key: "UUID-1", freeBytes: 0, totalBytes: 0)
let cardTwo = VolumeStatus(path: "/Volumes/Untitled 1", name: "Untitled", key: "UUID-2", freeBytes: 0, totalBytes: 0)
check([cardOne, cardTwo].visible(hidden: ["UUID-1"]).map(\.path), ["/Volumes/Untitled 1"], "only the chosen card hides")
check([cardOne, cardTwo].visible(hidden: []).count, 2, "nothing hidden")

// Pausing, and leftovers from a crash found by the startup scan.
tracker = Tracker()
started(tracker)
tracker.ingest(state(2, "started", "willSuspend"))
check(tracker.jobs[0].state, .paused, "paused")
tracker.ingest(state(3, "willResume", "started"))
check(tracker.jobs[0].state, .running, "resumed")
tracker.pruneAfterScan(silverstackStarted: nil)
check(tracker.jobs.count, 1, "a silent job survives the startup scan")
check(tracker.jobs[0].isWaiting, true, "nothing logged yet means waiting")
tracker.pruneAfterScan(silverstackStarted: Date())
check(tracker.jobs.isEmpty, true, "job from before Silverstack's launch was cut off")

// A queued job leaves the queue at its first task, but not because a different job moved.
tracker = Tracker()
started(tracker)
started(tracker, id: "second.job", job: "x-coredata://STORE-1/RenderJob/p199")
check(tracker.jobs.map(\.isWaiting), [true, true], "both queued")
tracker.ingest("I \(stamp(2)) <JBX:Z2z.dij> [1] MSG: CopyTaskExecution <a.MP4> [info ] copy [prog ] 7%")
check(tracker.jobs.map(\.isWaiting), [false, true], "only the job that began moved up")
tracker.ingest(state(3, "started", "aborted", "x-coredata://STORE-1/RenderJob/p199"))
check(tracker.jobs[1].isWaiting, false, "a job cancelled while queued leaves the queue")

// Two jobs started together keep their own ids, and frame counts never read as bytes.
tracker = Tracker()
let copy = "x-coredata://STORE-1/CopyJob/p198", render = "x-coredata://STORE-1/RenderJob/p199"
tracker.ingest("I \(stamp(1)) <JBX:aaa.aaa> [1] tasks will be executed in the following buckets:")
tracker.ingest(state(1, "scheduled", "started", copy))
tracker.ingest("I \(stamp(1)) <JBX:bbb.bbb> [1] tasks will be executed in the following buckets:")
tracker.ingest(state(1, "scheduled", "started", render))
check(tracker.jobs.map(\.id), ["aaa.aaa", "bbb.bbb"], "jobs paired in order")
var frames = JobInfo(title: "R")
frames.add(name: "C0013.MP4", size: 636, isDone: false)
tracker.setInfo(frames, forJob: "bbb.bbb")
check(tracker.jobs[1].showsBytes, false, "render sizes are frames")
var overcounted = info(done: 500, doneTasks: 9)
overcounted.alreadyDoneBytes = 500
tracker.setInfo(overcounted, forJob: "aaa.aaa")
check(tracker.jobs[0].doneBytes, 100, "done bytes never pass the total")
check(tracker.jobs[0].doneTasks, 2, "done tasks never pass the total")

check(Format.duration(95), "1m 35s", "minutes")
check(Format.duration(3700), "1h 1m", "hours")
check(Format.bytes(91.26e9), "91.3 GB", "gigabytes")

// The menu bar follows the first job that is actually working, and counts queued ones.
var working = Job(id: "w", url: "", kind: "Copy", startedAt: Date(timeIntervalSince1970: 0), lastActivity: Date())
working.info = JobInfo(title: "R", totalBytes: 100, totalTasks: 2, alreadyDoneBytes: 25)
working.currentFile = "a.MP4"
let waiting = Job(id: "q", url: "", kind: "Render", startedAt: Date(), lastActivity: Date())
let at = Date(timeIntervalSince1970: 100)
let shown = ["w": Readout(speed: "466.6 MB/s", remaining: "5m 0s")]
check(MenuBarStatus.text(for: [waiting], options: [.percent, .jobCount], readouts: shown), "", "nothing while only queued")
check(MenuBarStatus.text(for: [waiting, working], options: [.percent], readouts: shown), "25%", "percent of the working job")
check(MenuBarStatus.text(for: [working, waiting], options: [.percent, .remaining, .jobCount], readouts: shown),
      "25% · 5m 0s · 2 jobs", "every readout")
check(MenuBarStatus.text(for: [working], options: [.jobCount], readouts: shown), "1 job", "singular")
check(MenuBarStatus.text(for: [working], options: [.percent, .speed], readouts: shown), "25% · 466.6 MB/s", "speed after percent")
check(MenuBarStatus.text(for: [working], options: [.percent, .speed, .remaining], readouts: [:]), "25%", "no speed or time before 3 s")

// Speed and time left: nothing for 3 s, then the last 3 s, then the last 20 s.
func second(_ value: Double) -> Date { Date(timeIntervalSince1970: value) }
var pace = Pace()
for t in stride(from: 0.0, through: 2.5, by: 0.5) { pace.add(second(t), bytes: t * 100e6, fraction: t / 100) }
check(pace.readout(at: second(2.5), showsBytes: true), nil, "blank for the first 3 s")
for t in stride(from: 3.0, through: 10, by: 0.5) { pace.add(second(t), bytes: (t < 7 ? t * 100e6 : 700e6 + (t - 7) * 400e6), fraction: t / 100) }
check(pace.readout(at: second(10), showsBytes: true)?.speed, "400.0 MB/s", "last 3 s until 20 s have passed")
check(pace.readout(at: second(10), showsBytes: true)?.remaining, "1m 30s", "time left from the same 3 s")
for t in stride(from: 10.5, through: 30, by: 0.5) { pace.add(second(t), bytes: 700e6 + (t - 7) * 400e6, fraction: 0.1 + (t - 10) / 200) }
check(pace.readout(at: second(30), showsBytes: true)?.speed, "400.0 MB/s", "then the last 20 s")
check(pace.readout(at: second(30), showsBytes: true)?.remaining, "2m 40s", "time left over 20 s")
check(pace.readout(at: second(30), showsBytes: false)?.speed, nil, "renders keep their FPS")
var stuck = Pace()
for t in stride(from: 0.0, through: 25, by: 0.5) { stuck.add(second(t), bytes: 5e9, fraction: 0.5) }
check(stuck.readout(at: second(25), showsBytes: true), Readout(speed: "—", remaining: "—", bytesPerSecond: 0), "nothing moved in 20 s")
check(Format.speed(3.214e9), "3.21 GB/s", "gigabytes per second")

// A verify job is named after the disk it reads back.
var verify = Job(id: "v", url: "", kind: "Verify", startedAt: Date(), lastActivity: Date())
verify.info = JobInfo(title: "D004", totalTasks: 1)
check(verify.title, "D004", "no disks known yet")
verify.info?.verified = ["A6MT3_20TB"]
check([verify.title, verify.verifyLabel ?? ""], ["A6MT3_20TB", "Verify D004"], "one destination disk")
verify.info?.verified = ["D004"]
check([verify.title, verify.verifyLabel ?? "-"], ["D004 (card)", "-"], "the card itself")
verify.info?.verified = ["A6MT3_TB", "BACKUP", "D004", "MAIN"]
check([verify.title, verify.verifyLabel ?? ""], ["D004", "Verify on 3 disks"], "every copy at once")

// Each readout part keeps room for its usual widest form.
check(MenuBarStatus.room(for: "9%"), "00%", "one-digit percentage")
check(MenuBarStatus.room(for: "42%"), "00%", "two-digit percentage")
check(MenuBarStatus.room(for: "13.2 MB/s"), "000.0 MB/s", "speed")
check(MenuBarStatus.room(for: "1m 5s"), "1m 05s", "one-digit seconds")
check(MenuBarStatus.room(for: "7s"), "07s", "seconds alone")
check(MenuBarStatus.room(for: "2m 10s"), "2m 10s", "two-digit seconds")
check(MenuBarStatus.room(for: "1h 2m"), "1h 2m", "hours and minutes")
check(MenuBarStatus.room(for: "2 jobs"), "2 jobs", "job count")
check(MenuBarStatus.room(for: "Done"), "Done", "words")
check(["9%", "3.21 GB/s", "1m 5s", "58s", "1h 2m", "2 jobs", "Done"].map(MenuBarStatus.alignsRight),
      [true, true, true, true, true, false, false], "numbers align right, words left")

// The pill: circle first, then the width, then the text.
check(PillShape(openness: 0), PillShape(openness: -1), "closed")
check(PillShape(openness: 0.15).alpha, 0.5, "circle fading in")
check(PillShape(openness: 0.3).widen, 0, "still a circle when fully faded in")
check(PillShape(openness: 1), PillShape(openness: 2), "open")
check(PillShape(openness: 1).widen, 1, "full width at the end")
var quiet = working
quiet.lastActivity = at.addingTimeInterval(-25)
check(MenuBarStatus.tone(for: [working], slow: false, green: false, quietAfter: 20, now: at), .neutral, "copying normally")
check(MenuBarStatus.tone(for: [working], slow: true, green: false, quietAfter: 20, now: at), .orange, "slow card")
check(MenuBarStatus.tone(for: [quiet], slow: false, green: false, quietAfter: 20, now: at), .orange, "no update for 25 s")
var erring = working
erring.errors = 1
check(MenuBarStatus.tone(for: [erring, quiet], slow: true, green: false, quietAfter: 20, now: at), .red, "errors beat slow")
var failedJob = working
failedJob.state = .failed
check(MenuBarStatus.tone(for: [failedJob], slow: false, green: true, quietAfter: 20, now: at), .red, "failed stays red")
check(MenuBarStatus.tone(for: [], slow: false, green: true, quietAfter: 20, now: at), .green, "success")

// Card groups come from full card names, or the camera letter of reel-style names.
var rules = CardRules.standard
check(rules.group(of: "A015CAZH"), .camera, "reel name is a camera card")
check(rules.group(of: "CANTAR_SD"), .audio, "full name is audio")
check(rules.group(of: "cantar_sd"), .audio, "names ignore case")
check(rules.group(of: "CANTAR_SD_2"), .audio, "names match the start")
check(rules.group(of: "A6MT3_20TB"), .other, "drive name is other")
check(rules.group(of: "DJI"), .other, "short name is other")
check(rules.group(of: "K001"), .other, "unassigned letter is other")
rules.setEntries(" s, a ,mixpre,, S", for: .audio)
check(rules.text(for: .audio), "S, A, MIXPRE", "entries cleaned")
check(rules.text(for: .camera), "B, C, D, E, F, G, H", "moved letter leaves the other group")
check(rules.group(of: "S004_261103"), .audio, "letter entry")
check(rules.group(of: "MIXPRE"), .audio, "name entry")

// Real copy speed comes from file sizes over copy-phase times, not Silverstack's speed figure.
func line(_ second: Int, _ file: String, _ rest: String, verb: String = "MSG") -> String {
    let stamp = String(format: "2026-11-02 09:%02d:%02d.000+0000", 33 + second / 60, second % 60)
    return "I \(stamp) <JBX:Z2z.dij> [1] \(verb): CopyTaskExecution <\(file)> \(rest)"
}
let logDates = DateFormatter()
logDates.locale = Locale(identifier: "en_US_POSIX")
logDates.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSZ"
func time(_ second: Int) -> Date { logDates.date(from: String(format: "2026-11-02 09:%02d:%02d.000+0000", 33 + second / 60, second % 60))! }
tracker = Tracker()
started(tracker)
var sourced = JobInfo(title: "REEL")
sourced.add(name: "a.MXF", size: 15_000e6, isDone: false, source: "A015CAZH")
sourced.add(name: "b.MXF", size: 6_000e6, isDone: false, source: "A015CAZH")
tracker.setInfo(sourced, forJob: "Z2z.dij")
tracker.ingest(line(0, "a.MXF", "[info ] copy [prog ] 0%"))
tracker.ingest(line(1, "a.MXF", "[prog ] 1% [spd  ] 716.8 MB (716,827,376.3 bytes)/s"))
let watch = SpeedWatch()
check(watch.update(jobs: tracker.jobs, rules: .standard, now: time(20)).isEmpty, true, "nothing to judge before 30 s")
check(watch.update(jobs: tracker.jobs, rules: .standard, now: time(29)).isEmpty, true, "a 15 GB clip may still be fast at 29 s")
check(watch.update(jobs: tracker.jobs, rules: .standard, now: time(31)).map(\.text), ["Slow: 483 MB/s (min 500) · A015CAZH"],
      "unfinished after 31 s: at most 483 MB/s")
tracker.ingest(line(75, "a.MXF", "[info ] verify [prog ] 51%"))
check(watch.update(jobs: tracker.jobs, rules: .standard, now: time(76)).map(\.text), ["Slow: 200 MB/s (min 500) · A015CAZH"],
      "finished copy gives the exact speed")
var lenient = CardRules.standard
lenient.minimum[.camera] = 150
check(watch.update(jobs: tracker.jobs, rules: lenient, now: time(76)).isEmpty, true, "fast enough for its minimum")
// Without verify the copy phase ends with the file.
tracker.ingest(line(76, "b.MXF", "[info ] copy [prog ] 0%"))
tracker.ingest(line(96, "b.MXF", "fileToolResult([copiedSize: 6000000000])", verb: "FIN"))
check(tracker.jobs[0].copies.map(\.name), ["a.MXF", "b.MXF"], "copy-only file recorded at FIN")
check(watch.update(jobs: tracker.jobs, rules: .standard, now: time(97)).map(\.text), ["Slow: 221 MB/s (min 500) · A015CAZH"],
      "recent copies add up, without the idle second between them")
check(watch.update(jobs: tracker.jobs, rules: .standard, now: time(200)).isEmpty, true, "old copies stop counting")
tracker.ingest("I 2026-11-02 09:36:22.000+0000 <JBSTE> [1] state transition: something new")
check(tracker.unrecognised, 1, "changed format is counted")

// Only the app's own log is followed, not a helper's written alongside it.
check(["com.pomfort.SilverstackXT9 2026-11-10--10-52-41-000.log", "com.pomfort.SilverstackLab8 2024-05-14--09-00-00-000.log",
       "com.pomfort.SilverstackFileToolService 2026-11-10--10-52-41-897.log", "notes.txt"].map(LogFollower.isAppLog),
      [true, true, false, false], "app logs only")

// Past jobs: saved between launches, and the menu's choice of how many.
func pastJob(_ id: String, endedDaysAgo days: Double, now: Date) -> Job {
    var job = Job(id: id, url: "x-coredata://S/CopyJob/p1", kind: "Copy", startedAt: now, lastActivity: now)
    job.state = .succeeded
    job.endedAt = now.addingTimeInterval(-days * 86400)
    job.info = JobInfo(title: "CARD_\(id)", totalBytes: 5e9, totalTasks: 3)
    return job
}
let noon = ISO8601DateFormatter().date(from: "2026-11-18T12:00:00Z")!
var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(identifier: "UTC")!
let finishedJobs = [pastJob("a", endedDaysAgo: 0.1, now: noon), pastJob("b", endedDaysAgo: 1, now: noon),
                    pastJob("c", endedDaysAgo: 20, now: noon)]
let savedJobs = PastJob.merge(finishedJobs, into: [], now: noon)
check(savedJobs.map(\.id), ["a", "b"], "newest first, older than 14 days dropped")
let reloaded = try! JSONDecoder().decode([PastJob].self, from: JSONEncoder().encode(savedJobs)).map(\.job)
check(reloaded.map(\.title), ["CARD_a", "CARD_b"], "titles survive a relaunch")
check(reloaded.map(\.state), [.succeeded, .succeeded], "states survive a relaunch")
check(reloaded[0].info?.totalBytes, 5e9, "sizes survive a relaunch")
var renamed = finishedJobs[0]
renamed.info?.title = "LATER"
check(PastJob.merge([renamed], into: savedJobs, now: noon).map { $0.title ?? "" }, ["LATER", "CARD_b"], "a job updates in place")
let pastRows = RecentRow.group(reloaded)
check(PastJobsShown.today.pick(pastRows, now: noon, calendar: utc).map(\.title), ["CARD_a"], "today only")
check(PastJobsShown.week.pick(pastRows, now: noon, calendar: utc).count, 2, "this week")
check(PastJobsShown.last5.pick(pastRows, now: noon).count, 2, "last 5 of 2")

// Several jobs at once: copies and verifies combined apart, as chosen in Settings.
func running(_ id: String, _ kind: String) -> Job {
    var job = Job(id: id, url: "", kind: kind, startedAt: Date(), lastActivity: Date())
    job.info = JobInfo(title: id, totalBytes: 100, totalTasks: 2)
    job.currentFile = "a.MOV"
    return job
}
let c1 = running("c1", "Copy"), c2 = running("c2", "Copy"), v1 = running("v1", "Verify"), r1 = running("r1", "Render")
var r1Speed = r1; r1Speed.speed = "48 fps"
let rates = ["c1": Readout(speed: "300.0 MB/s", bytesPerSecond: 300e6), "c2": Readout(speed: "100.0 MB/s", bytesPerSecond: 100e6),
             "v1": Readout(speed: "1.50 GB/s", bytesPerSecond: 1.5e9)]
check(CombinedSpeed.text(for: [c1, c2], following: c1, readouts: rates, mode: .total), "400.0 MB/s", "total of two copies")
check(CombinedSpeed.text(for: [c1, c2], following: c1, readouts: rates, mode: .average), "200.0 MB/s", "average")
check(CombinedSpeed.text(for: [c1, c2], following: c1, readouts: rates, mode: .slowest), "100.0 MB/s", "slowest")
check(CombinedSpeed.text(for: [c1, c2], following: c1, readouts: rates, mode: .fastest), "300.0 MB/s", "fastest")
check(CombinedSpeed.text(for: [c1, c2], following: c1, readouts: rates, mode: .first), "300.0 MB/s", "first job only")
check(CombinedSpeed.text(for: [c1, c2, v1], following: c1, readouts: rates, mode: .total),
      "Copy 400.0 MB/s · Verify 1.50 GB/s", "copy and verify apart")
check(CombinedSpeed.text(for: [c1, c2, v1], following: c1, readouts: rates, mode: .total, both: false), "400.0 MB/s",
      "only the followed kind where room is short")
check(CombinedSpeed.text(for: [v1, c1], following: v1, readouts: rates, mode: .total, both: false), "1.50 GB/s", "verify followed")
check(CombinedSpeed.text(for: [c1, c2], following: c1, readouts: ["c1": Readout(speed: "—", bytesPerSecond: 0)], mode: .total),
      "—", "nothing moved")
check(CombinedSpeed.text(for: [c1, c2], following: c1, readouts: [:], mode: .total), nil, "not measured yet")
check(CombinedSpeed.text(for: [c1, v1], following: c1, readouts: ["v1": rates["v1"]!], mode: .total), "Verify 1.50 GB/s",
      "only the other kind measured yet")
check(CombinedSpeed.text(for: [c1, v1], following: c1, readouts: ["v1": rates["v1"]!], mode: .total, both: false), nil,
      "the island waits for its own kind")
check(CombinedSpeed.text(for: [r1Speed, c1], following: r1Speed, readouts: rates, mode: .total), "48 fps", "a render keeps its FPS")
check(MenuBarStatus.text(for: [c1, c2], options: [.speed], readouts: rates, speedMode: .total), "400.0 MB/s", "menu bar total")
// Time left: the longest of all running jobs, whichever one is followed.
let lefts = ["c1": Readout(remaining: "1m 0s", secondsLeft: 60), "v1": Readout(remaining: "5m 0s", secondsLeft: 300),
             "c2": Readout(remaining: "—")]
check(LongestRemaining.text(for: [c1, v1], following: c1, readouts: lefts), "5m 0s", "longest time left")
check(LongestRemaining.text(for: [c1, c2, v1], following: c1, readouts: lefts), "5m 0s",
      "a job that doesn't move while others do is waiting for a slot")
check(CombinedSpeed.text(for: [c1, c2], following: c1,
                         readouts: ["c1": Readout(speed: "300.0 MB/s", bytesPerSecond: 300e6), "c2": Readout(speed: "—", bytesPerSecond: 0)],
                         mode: .slowest), "300.0 MB/s", "a job waiting for a slot isn't the slowest")

// Quiet jobs: waiting for a slot while another moves, stuck only when nothing moves.
var quietVerify = running("qv", "Verify"); quietVerify.lastActivity = second(0)
var busyVerify = running("bv", "Verify"); busyVerify.lastActivity = second(55)
check(Quiet.isStuck(quietVerify, among: [quietVerify, busyVerify], after: 20, now: second(60)), false, "waiting for a slot")
check(Quiet.isWaitingForSlot(quietVerify, among: [quietVerify, busyVerify], after: 20, now: second(60)), true, "slot wait seen")
check(MenuBarStatus.tone(for: [quietVerify, busyVerify], slow: false, green: false, quietAfter: 20, now: second(60)), .neutral,
      "no orange while another job moves")
busyVerify.lastActivity = second(10)
check(MenuBarStatus.tone(for: [quietVerify, busyVerify], slow: false, green: false, quietAfter: 20, now: second(60)), .orange,
      "orange when nothing moves")

// One-line rows name the card a verify reads back as well as the disk.
var lineVerify = running("lv", "Verify")
lineVerify.info = JobInfo(title: "A001_C001", totalTasks: 1)
lineVerify.info?.verified = ["RAID_MASTER"]
check(lineVerify.lineTitle, "A001_C001 → RAID_MASTER", "card and disk")
lineVerify.info?.verified = ["A001_C001"]
check(lineVerify.lineTitle, "A001_C001 (card)", "the card itself")
check(c1.lineTitle, "c1", "an offload keeps its card name")
check(MenuBarStatus.text(for: [c1, v1], options: [.remaining], readouts: lefts), "5m 0s", "menu bar shows the longest")
check(LongestRemaining.text(for: [c2], following: c2, readouts: lefts), "—", "only a stalled job")
check(LongestRemaining.text(for: [c1], following: c1, readouts: [:]), nil, "nothing measured yet")
// An offload's copy speed counts only time spent copying, not the verify after each file.
var copier = running("cp", "Copy")
copier.info = JobInfo(title: "A001", sizes: ["a.MOV": 400e6, "b.MOV": 400e6], totalBytes: 800e6, totalTasks: 2)
copier.copies = [("a.MOV", second(0), second(1)), ("b.MOV", second(3), second(4))]
check(copier.copySpeed(now: second(10)), 400e6, "two 1 s copies with a verify gap between")
check(copier.copySpeed(now: second(100)), nil, "nothing copied in the last minute")
check(running("vv", "Verify").copySpeed(now: second(10)), nil, "verify jobs have no copy speed")
check([c1.kindTag, v1.kindTag, r1.kindTag], ["Copy", "Verify", "Transcode"], "kind beside the card name")

// DaVinci Resolve's render queue, as its scripting tool prints it.
let resolveText = """
DaVinci Resolve Script Interpreter
BMRQ\ttrue
BMRJ\tj1\tComplete\t100\t\t1194639\t88826\tB018C001_261204T3.mxf and more\tTL
BMRJ\tj2\tRendering\t4\t430000\t\t100544\tC007C001_261204VB.mxf and more\tTL
BMRJ\tj3\tReady for background render\t0\t\t\t109433\tD016C001_26120371.mxf\tTL
BMRJ\tj4\tReady\t0\t\t\t1000\t\tOld timeline
"""
let parsed = ResolveRender.parse(resolveText)
check(parsed?.rendering, true, "Resolve is rendering")
check(parsed?.jobs.count, 4, "four jobs in the queue")
check(parsed?.jobs.map(\.title), ["B018C001_261204T3 + more", "C007C001_261204VB + more", "D016C001_26120371", "Old timeline"], "first clip names")
check(ResolveRender.parse("DaVinci Resolve Script Interpreter\n") == nil, true, "no answer from Resolve")
let renders = parsed?.jobs ?? []
check(renders.map { $0.state(rendering: true) }, [.succeeded, .running, .running, .running], "states while rendering")
check(renders[3].state(rendering: false), nil, "a plain Ready job is ignored while nothing renders")
let queue = ResolveQueue()
queue.update(renders, rendering: true, now: second(0))
check(queue.jobs.map(\.id), ["resolve-j2", "resolve-j3", "resolve-j4"], "finished renders already in the queue are history")
check(queue.jobs.map(\.isWaiting), [false, true, true], "only the rendering job is under way")
check(queue.jobs.first?.fraction, 0.04, "Resolve's own percentage")
check(queue.jobs.first?.kindTag, "Resolve", "tag beside the name")
// 96% of 100544 frames in 430 s: 224.47 FPS.
check(queue.readout(for: "resolve-j2")?.speed, "224 FPS", "FPS from frames left over time left")
check(queue.readout(for: "resolve-j2")?.remaining, "7m 10s", "Resolve's own time left")
var doneRenders = renders
doneRenders[1].status = "Complete"; doneRenders[1].percent = 100; doneRenders[1].msLeft = nil; doneRenders[1].msTaken = 450000
queue.update(doneRenders, rendering: true, now: second(500))
check(queue.recent.map(\.id), ["resolve-j2"], "a render seen finishing goes to past jobs")
check(queue.recent.first?.startedAt, second(50), "its start from Resolve's render time")
check(queue.recent.first?.isRender, true, "blue tick")
queue.update(doneRenders, rendering: true, now: second(510))
check(queue.jobs.map(\.id), ["resolve-j3", "resolve-j4"], "gone from the list after 8 s")
check(ResolveRender.script.contains("\t"), false, "the Lua script keeps its escapes")
// The menu bar follows Resolve first when chosen, otherwise Silverstack's jobs keep their place.
let mixed = [c1] + queue.jobs + [v1]
check(MenuBarStatus.ordered(mixed, first: .resolve).map(\.id), queue.jobs.map(\.id) + [c1.id, v1.id], "Resolve first")
check(MenuBarStatus.ordered(mixed, first: .silverstack).map(\.id), mixed.map(\.id), "Silverstack first")
// The menu bar figures in the order dragged in Settings.
check(MenuBarOptions.order(nil).map(\.key), ["percent", "speed", "remaining", "jobs"], "standard order")
check(MenuBarOptions.order("remaining,percent,bogus,percent").map(\.key), ["remaining", "percent", "speed", "jobs"], "saved order, missing ones after")
check(MenuBarOptions.move(.jobCount, to: .percent, in: MenuBarOptions.figures).map(\.key), ["jobs", "percent", "speed", "remaining"], "dragged to the front")
check(MenuBarOptions.move(.percent, to: .remaining, in: MenuBarOptions.figures).map(\.key), ["speed", "remaining", "percent", "jobs"], "dragged further along")
check(MenuBarStatus.text(for: [c1, v1], options: [.percent, .remaining], readouts: lefts, order: MenuBarOptions.order("remaining,percent")),
      "5m 0s · " + MenuBarStatus.text(for: [c1, v1], options: [.percent], readouts: lefts), "time left before the percentage")
check(Format.fps(23.456), "23.5 FPS", "slow renders keep a decimal")

// Web Push encryption, against the worked example in RFC 8291 (section 5 and appendix A).
let rfcSender = try! P256.KeyAgreement.PrivateKey(rawRepresentation: Base64URL.decode("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")!)
let rfcBody = try! WebPush.encrypt(Data("When I grow up, I want to be a watermelon".utf8),
    p256dh: Base64URL.decode("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4")!,
    auth: Base64URL.decode("BTBZMqHH6r4Tts7J_aSIgg")!, ephemeral: rfcSender, salt: Base64URL.decode("DGv6ra1nlYgDCS1FRnbzlw")!)
check(Base64URL.encode(rfcBody.prefix(86)), "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8", "RFC 8291 header")
check(Base64URL.encode(rfcBody.dropFirst(86)), "8pfeW0KbunFT06SuDKoJH9Ql87S1QUrdirN6GcG7sFz1y1sqLgVi1VhjVkHsUoEsbI_0LpXMuGvnzQ", "RFC 8291 ciphertext")
// The request is signed with the Mac's key, for the push service's own address.
let macKey = P256.Signing.PrivateKey()
let auth = try! WebPush.authorization(endpoint: URL(string: "https://web.push.apple.com/QGuQyavXutnMei")!, key: macKey, now: second(0))
let token = auth.dropFirst("vapid t=".count).components(separatedBy: ", k=")
let jwt = token[0].split(separator: ".").map(String.init)
check(token[1], WebPush.publicKey(of: macKey), "the Mac's public key")
let claims = try! JSONSerialization.jsonObject(with: Base64URL.decode(jwt[1])!) as! [String: Any]
check(claims["aud"] as? String, "https://web.push.apple.com", "audience is the push service")
check(claims["exp"] as? Int, Int(second(0).timeIntervalSince1970) + 43200, "valid 12 hours")
let signature = try! P256.Signing.ECDSASignature(rawRepresentation: Base64URL.decode(jwt[2])!)
check(macKey.publicKey.isValidSignature(signature, for: Data("\(jwt[0]).\(jwt[1])".utf8)), true, "token signature")
// What the page's Copy button gives.
let pasted = #"{"v":1,"k":"KEY","device":"iPhone","endpoint":"https://web.push.apple.com/abc","keys":{"p256dh":"BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4","auth":"BTBZMqHH6r4Tts7J_aSIgg"}}"#
check(Phone.parse(pasted, expectedKey: "KEY")?.device, "iPhone", "a pasted phone")
check(Phone.parse(pasted, expectedKey: "OTHER") == nil, true, "made for another Mac's key")
check(Phone.parse("hello", expectedKey: "KEY") == nil, true, "not a phone")

// Messages for the phone.
func job(_ id: String, _ kind: String, _ state: JobState, start: Double, end: Double? = nil, active: Double? = nil) -> Job {
    var job = Job(id: id, url: "", kind: kind, startedAt: second(start), lastActivity: second(active ?? end ?? start))
    job.info = JobInfo(title: id, totalBytes: 100e9, totalTasks: 2)
    job.currentFile = "a.MOV"
    job.state = state
    job.endedAt = end.map(second)
    return job
}
let phoneWatch = PhoneWatch()
let oldJob = job("OLD", "Copy", .succeeded, start: 0, end: 5)
check(phoneWatch.update(live: [], finished: [oldJob], slow: [], now: second(10)), [], "jobs over at launch are not announced")
let a1 = job("A001", "Copy", .running, start: 100, active: 100)
check(phoneWatch.update(live: [a1], finished: [oldJob], slow: [], now: second(100)).count, 0, "nothing yet")
var a1Done = a1; a1Done.state = .succeeded; a1Done.endedAt = second(400)
var b1Failed = job("B001", "Verify", .failed, start: 150, end: 390); b1Failed.lastError = "Checksum mismatch"
let pEnded = phoneWatch.update(live: [b1Failed], finished: [a1Done, oldJob], slow: [], now: second(401))
check(pEnded.map(\.event), [.failed, .eachFinished], "a failure and a finished job")
check(pEnded.first?.title, "❌ Verify failed: B001", "failure title")
check(pEnded.first?.body, "Checksum mismatch", "failure reason")
check(phoneWatch.update(live: [], finished: [a1Done, b1Failed], slow: [], now: second(430)), [], "waits a minute before the summary")
let pSummary = phoneWatch.update(live: [], finished: [a1Done, b1Failed], slow: [], now: second(462))
check(pSummary.map(\.title), ["⚠️ Jobs done · 1 failed or stopped"], "summary after a minute idle")
check(pSummary.first?.body, "A001 · 100.0 GB · 5m 0s", "cards, size, time taken")
check(phoneWatch.update(live: [], finished: [a1Done, b1Failed], slow: [], now: second(600)), [], "summary sent once")
// Stuck: only when nothing else moves, once.
let pQuiet = job("C001", "Copy", .running, start: 1000, active: 1000)
_ = phoneWatch.update(live: [pQuiet], finished: [], slow: [], now: second(1000))
let pMoving = job("D001", "Copy", .running, start: 1000, active: 1125)
check(phoneWatch.update(live: [pQuiet, pMoving], finished: [], slow: [], now: second(1125)), [], "not stuck while another moves")
check(phoneWatch.update(live: [pQuiet], finished: [], slow: [], now: second(1130)).map(\.event), [.stuck], "stuck after 2 minutes alone")
check(phoneWatch.update(live: [pQuiet], finished: [], slow: [], now: second(1140)), [], "stuck sent once")
let slowCard = SlowCard(jobID: "C001", card: "A002", group: .camera, speed: 310, minimum: 500)
let slowMessages: [PhoneMessage] = phoneWatch.update(live: [pQuiet], finished: [], slow: [slowCard], now: second(1141))
check(slowMessages.first?.title, "🐢 Slow copy: A002", "slow card")
check(PhoneWatch.names(["A", "B", "C", "D", "E", "F", "G"]), "A, B, C, D, E +2 more", "five names then a count")
var renderJob = job("resolve-1", "Resolve", .succeeded, start: 0, end: 600)
renderJob.info?.title = "C007C001 + more"
check(PhoneWatch.summary([a1Done, renderJob], now: second(700))?.body, "A001 · 100.0 GB · Resolve: C007C001 + more · 10m 0s", "renders named apart")

// Through the relay: the phone's address sealed to the Mac's key, live status sealed for the phones.
let pairMac = P256.KeyAgreement.PrivateKey()
let pairBox = try! RelayBox.sealPair("{\"endpoint\":\"x\"}", to: pairMac.publicKey)
check(RelayBox.openPair(pairBox, with: pairMac), "{\"endpoint\":\"x\"}", "the Mac opens the phone's box")
check(RelayBox.openPair(pairBox, with: P256.KeyAgreement.PrivateKey()), nil, "another Mac can't")
check(RelayBox.mailbox(for: Data(repeating: 1, count: 65)).count, 43, "mailbox named after the key")
let liveKey = WebPush.randomBytes(16)
let liveBox = try! RelayBox.sealLive(Data("status".utf8), key: liveKey)
check(RelayBox.openLive(liveBox, key: liveKey), Data("status".utf8), "the page opens live status")
check(RelayBox.openLive(liveBox, key: WebPush.randomBytes(16)), nil, "not without the key")
var liveRunning = job("A001", "Copy", .running, start: 0, active: 50)
liveRunning.active = ["a.MOV": 0.5]; liveRunning.info?.sizes = ["a.MOV": 100e9]
let liveQueued = { var j = job("V1", "Verify", .running, start: 0); j.currentFile = nil; return j }()
let status = LiveStatus.make(mac: "Mac Studio", jobs: [liveRunning, liveQueued], recent: [a1Done],
                             readouts: ["A001": Readout(speed: "466.6 MB/s", remaining: "2m 0s")], now: second(500))
check(status.jobs.map(\.state), ["running", "waiting"], "live rows")
check(status.jobs.first?.percent, 50, "percentage")
check(status.jobs.first?.speed, "466.6 MB/s", "speed")
check(status.jobs.first?.left, "2m 0s", "time left")

// Average speed, one message for a card's verifies, details for the phone page.
var avgJob = job("AVG", "Copy", .succeeded, start: 0, end: 200); avgJob.workStarted = second(100)
check(avgJob.averageSpeed, 1e9, "average from the first file to the end")
let verifyWatch = PhoneWatch()
_ = verifyWatch.update(live: [], finished: [], slow: [], now: second(0))
func diskVerify(_ disk: String, _ state: JobState, end: Double? = nil) -> Job {
    var j = job("V-\(disk)", "Verify", state, start: 0, end: end); j.info?.title = "A002"; j.info?.verified = ["A002", disk]; j.workStarted = second(100); return j
}
check(verifyWatch.update(live: [diskVerify("RAID", .succeeded, end: 300), diskVerify("SHUTTLE", .running)], finished: [], slow: [], now: second(300)).filter { $0.event == .eachFinished }, [],
      "first disk's verify waits for the others")
let verified = verifyWatch.update(live: [], finished: [diskVerify("RAID", .succeeded, end: 300), diskVerify("SHUTTLE", .succeeded, end: 400)], slow: [], now: second(400))
check(verified.map(\.title), ["✅ Verify done: A002 → RAID, SHUTTLE"], "one message once the last verify is done")
check(verified.first?.body, "100.0 GB · 5m 0s · avg 416.7 MB/s per disk", "size, time, average per disk")
let detailRows = LiveStatus.details(avgJob)
check(detailRows.first, ["Size", "100.0 GB"], "details start with the size")
check(detailRows.contains(["Average speed", Format.speed(1e9)]), true, "details have the average")

// A job just started is sent to the page only once its speed is measured.
var startStatus = LiveStatus(mac: "M", at: 0, jobs: [.init(title: "A", kind: "Copy", state: "running")])
check(startStatus.measured, false, "no speed yet")
startStatus.jobs[0].speed = Readout.stalled
check(startStatus.measured, false, "nothing moved yet")
startStatus.jobs[0].speed = "480 MB/s"
startStatus.jobs.append(.init(title: "V", kind: "Verify", state: "waiting"))
check(startStatus.measured, true, "first speed reading, waiting jobs don't count")

if failures == 0 { print("All tests passed") } else { exit(1) }
