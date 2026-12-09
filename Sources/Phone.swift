import AppKit
import CryptoKit
import CoreImage.CIFilterBuiltins

/// Sends DIT Monitor's messages to the phones added in Settings, through each phone's own push
/// service: no server of ours. Holds this Mac's signing key, the phones, and messages waiting for
/// the internet to come back.
final class PhoneCenter: ObservableObject {
    static let shared = PhoneCenter()
    static let page = "https://briantoma.github.io/DITMonitor/phone/"
    /// On set the Mac is often offline: a message is tried again for 5 minutes, then dropped.
    static let retryFor: TimeInterval = 300
    static let retryEvery: TimeInterval = 20
    /// "Only when I'm away from the Mac": no keyboard or mouse for this long.
    static let awayAfter: TimeInterval = 300
    static let setupPrefix = "ditmonitor-setup:"
    /// DIT Monitor's relay (Cloudflare): pairing mailboxes and live status, encrypted end to end.
    static let standardRelay = "https://dit-monitor-relay.briantoma.workers.dev"
    /// Live status: every minute while jobs run, sooner when a job starts, ends or fails.
    static let liveEvery: TimeInterval = 60
    static let liveSoonest: TimeInterval = 10
    /// The relay failing this long gives one Mac notification, until it works again.
    static let relayAlertAfter: TimeInterval = 120

    private let defaults = UserDefaults.standard

    @Published private(set) var phones: [Phone] { didSet { save() } }
    /// The master switch, also in the menu bar menu. Off sends nothing and keeps nothing.
    @Published var sending: Bool { didSet { defaults.set(sending, forKey: "phone.sending") } }
    @Published var onlyWhenAway: Bool { didSet { defaults.set(onlyWhenAway, forKey: "phone.onlyWhenAway") } }
    @Published var events: Set<PhoneEvent> { didSet { defaults.set(events.map(\.rawValue).sorted(), forKey: "phone.events") } }
    /// How messages name this Mac; empty means its name in System Settings.
    @Published var macName: String { didSet { defaults.set(macName, forKey: "phone.macName") } }
    @Published private(set) var lastSent: Date?
    @Published private(set) var waiting = 0
    /// Live progress on the phone page, through the relay. Off until chosen.
    @Published var live: Bool {
        didSet {
            defaults.set(live, forKey: "phone.live")
            if !live { putLive(LiveStatus(mac: shownMacName, at: Int(Date().timeIntervalSince1970), off: true), force: true) }
            lastShape = nil
        }
    }
    /// Why the relay last failed, and since when; nil while it answers.
    @Published private(set) var relayProblem: String?
    @Published private(set) var relayDownSince: Date?
    private var relayAlerted = false
    /// Another relay's address; empty means DIT Monitor's own.
    @Published var customRelay: String { didSet { defaults.set(customRelay, forKey: "phone.relay") } }
    /// "Add a Phone" is open: the relay's mailbox is checked every 2 s for the phone.
    @Published var adding = false {
        didSet {
            pairTimer?.invalidate()
            pairTimer = nil
            guard adding else { return }
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkMailbox() }
            RunLoop.main.add(timer, forMode: .common)
            pairTimer = timer
        }
    }

    private var key: P256.Signing.PrivateKey
    private var outbox: [(message: PhoneMessage, phone: String, nextTry: Date)] = []
    private var timer: Timer?
    private var pairTimer: Timer?
    private var checkingMailbox = false
    private var lastLivePut = Date.distantPast
    private var lastShape: String?

    private init() {
        // The key lives with the phone list: either is useless without the other.
        if let raw = defaults.string(forKey: "phone.key").flatMap(Base64URL.decode),
           let saved = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            key = saved
        } else {
            key = P256.Signing.PrivateKey()
            defaults.set(Base64URL.encode(key.rawRepresentation), forKey: "phone.key")
        }
        phones = defaults.data(forKey: "phone.list").flatMap { try? JSONDecoder().decode([Phone].self, from: $0) } ?? []
        sending = defaults.object(forKey: "phone.sending") as? Bool ?? true
        onlyWhenAway = defaults.bool(forKey: "phone.onlyWhenAway")
        events = (defaults.stringArray(forKey: "phone.events")).map { Set($0.compactMap(PhoneEvent.init)) } ?? PhoneEvent.standard
        macName = defaults.string(forKey: "phone.macName") ?? ""
        live = defaults.bool(forKey: "phone.live")
        customRelay = defaults.string(forKey: "phone.relay") ?? ""
    }

    var relay: String {
        let custom = customRelay.trimmingCharacters(in: .whitespaces)
        return (custom.isEmpty ? Self.standardRelay : custom).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// The live channel, its key and the write key only this Mac has, made the first time.
    private func secret(_ name: String, bytes: Int) -> String {
        if let saved = defaults.string(forKey: name) { return saved }
        let made = Base64URL.encode(WebPush.randomBytes(bytes))
        defaults.set(made, forKey: name)
        return made
    }
    private var liveChannel: String { secret("phone.liveChannel", bytes: 18) }
    private var liveKey: String { secret("phone.liveKey", bytes: 16) }
    private var liveWriteKey: String { secret("phone.liveWriteKey", bytes: 24) }

    var publicKey: String { WebPush.publicKey(of: key) }
    var shownMacName: String { macName.isEmpty ? (Host.current().localizedName ?? "Mac") : macName }
    var isPaused: Bool { !sending }

    /// The page, told this Mac's public key, which it needs to turn notifications on, and its name
    /// for the Home Screen icon. The name goes after "#", which browsers never send to the server.
    var pageURL: URL {
        var parts = URLComponents(string: Self.page)!
        parts.queryItems = [URLQueryItem(name: "k", value: publicKey)]
        if !customRelay.trimmingCharacters(in: .whitespaces).isEmpty { parts.queryItems?.append(URLQueryItem(name: "r", value: relay)) }
        parts.percentEncodedFragment = "n=" + (shownMacName.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        return parts.url!
    }

    func qrCode(size: CGFloat) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(pageURL.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = (size / output.extent.width).rounded(.down)
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    // MARK: Phones

    /// Reads what the phone page copied. A phone already added is replaced, so adding it again
    /// after it became unreachable just works.
    /// Manual pairing: the code the page's Copy button gives, pasted into Settings.
    func add(code text: String) -> String? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Paste the code from the phone first: tap Manual pairing › Copy on the phone."
        }
        if text.contains(#""k""#), !text.contains(publicKey) {
            return "That was set up with another Mac's code. Scan this Mac's QR code on the phone, then copy again."
        }
        guard let phone = Phone.parse(text, expectedKey: publicKey) else {
            return "That isn't the code the DIT Monitor page copies. Tap Copy on the phone, then paste it again."
        }
        add(phone)
        return nil
    }

    /// Adds a phone and tells it so, with the keys its page needs for live progress.
    private func add(_ phone: Phone) {
        phones.removeAll { $0.endpoint == phone.endpoint }
        phones.append(phone)
        adding = false
        queue(PhoneMessage(event: .allDone, title: "✅ Phone added",
                           body: "Notifications from \(shownMacName) will arrive here.", created: Date()), to: [phone])
    }

    /// The phone page left its push address in this Mac's mailbox on the relay.
    private func checkMailbox() {
        guard !checkingMailbox, let url = URL(string: "\(relay)/pair/\(RelayBox.mailbox(for: key.publicKey.x963Representation))") else { return }
        checkingMailbox = true
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 10)) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.checkingMailbox = false
                // An empty mailbox (404) is the relay working.
                self.relayAnswered(response, data: data, error: error, fine: [200, 404])
                guard self.adding, (response as? HTTPURLResponse)?.statusCode == 200,
                      let box = data.flatMap({ String(data: $0, encoding: .utf8) }),
                      let agreement = try? P256.KeyAgreement.PrivateKey(rawRepresentation: self.key.rawRepresentation),
                      let text = RelayBox.openPair(box, with: agreement),
                      let phone = Phone.parse(text, expectedKey: self.publicKey) else { return }
                self.add(phone)
            }
        }.resume()
    }

    /// The name shown in Settings; the phone page names it "iPhone", "iPad" or "Android" at first.
    func rename(_ phone: Phone, to name: String) {
        guard let index = phones.firstIndex(where: { $0.id == phone.id }) else { return }
        phones[index].device = name
    }

    func remove(_ phone: Phone) {
        phones.removeAll { $0.id == phone.id }
        outbox.removeAll { $0.phone == phone.id }
        waiting = outbox.count
    }

    func sendTest(to phone: Phone) {
        let message = PhoneMessage(event: .allDone, title: "🔔 Test from \(shownMacName)",
                                   body: "Notifications from DIT Monitor will look like this.", created: Date())
        queue(message, to: [phone])
    }

    // MARK: Sending

    /// Messages from the job watcher: those switched on, unless paused, or only when away and the
    /// Mac is in use. Nothing is kept while paused.
    func handle(_ messages: [PhoneMessage], slowWarningOn: Bool) {
        guard sending, !phones.isEmpty else { return }
        if onlyWhenAway && Self.secondsSinceInput < Self.awayAfter { return }
        for message in messages where events.contains(message.event) {
            if message.event == .slow && !slowWarningOn { continue }
            queue(message, to: phones.filter { !$0.unreachable })
        }
    }

    static var secondsSinceInput: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func queue(_ message: PhoneMessage, to phones: [Phone]) {
        outbox += phones.map { (message, $0.id, Date()) }
        waiting = outbox.count
        flush()
        if timer == nil {
            let timer = Timer(timeInterval: Self.retryEvery, repeats: true) { [weak self] _ in self?.flush() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    private func flush() {
        let now = Date()
        outbox.removeAll { now.timeIntervalSince($0.message.created) > Self.retryFor }
        for (index, item) in outbox.enumerated() where item.nextTry <= now {
            outbox[index].nextTry = now.addingTimeInterval(Self.retryEvery)
            guard let phone = phones.first(where: { $0.id == item.phone }) else { continue }
            send(item.message, to: phone)
        }
        waiting = outbox.count
        if outbox.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func send(_ message: PhoneMessage, to phone: Phone) {
        let created = message.created
        var payload = message.payload(mac: shownMacName)
        payload["title"] = "DIT Monitor · \(shownMacName)"
        // A message held back while offline says when it happened.
        let late = Date().timeIntervalSince(created) > 60
        let when = late ? " · \(Self.clock.string(from: created))" : ""
        payload["body"] = message.body.isEmpty ? message.title + when : "\(message.title)\n\(message.body)\(when)"
        // Every message carries where this Mac's live status is, so the page finds it even if it missed one.
        payload["live"] = ["relay": relay, "channel": liveChannel, "key": liveKey, "mac": shownMacName]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              // Always high: every message shows a notification wanted at once. Android holds
              // normal-urgency pushes while the phone dozes, until Chrome next wakes.
              let request = try? WebPush.request(to: phone, payload: data, key: key, urgent: true) else { return }
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                guard let self else { return }
                if error != nil || status == 429 || status >= 500 { return }  // tried again later
                self.outbox.removeAll { $0.phone == phone.id && $0.message == message }
                self.waiting = self.outbox.count
                if (200..<300).contains(status) {
                    self.lastSent = Date()
                    self.mark(phone, unreachable: false)
                } else if status == 404 || status == 410 {
                    // The subscription is gone: the icon was deleted or notifications turned off.
                    self.mark(phone, unreachable: true)
                }
            }
        }.resume()
    }

    private func mark(_ phone: Phone, unreachable: Bool) {
        guard let index = phones.firstIndex(where: { $0.id == phone.id }), phones[index].unreachable != unreachable else { return }
        phones[index].unreachable = unreachable
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private func save() {
        if let data = try? JSONEncoder().encode(phones) { defaults.set(data, forKey: "phone.list") }
    }

    // MARK: Shared with another Mac

    /// This Mac's key and phones, for another Mac to send to the same phones under one icon.
    /// Secret: whoever has it can send to these phones, so it only goes to the clipboard.
    func copySetup() {
        let setup: [String: Any] = ["key": Base64URL.encode(key.rawRepresentation),
                                    "phones": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(phones))) ?? []]
        guard let data = try? JSONSerialization.data(withJSONObject: setup) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.setupPrefix + Base64URL.encode(data), forType: .string)
    }

    /// Takes another Mac's setup: its key replaces this one's, so phones added here before
    /// with the old key are dropped, and its phones are added.
    func pasteSetup() -> String? {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.hasPrefix(Self.setupPrefix),
              let data = Base64URL.decode(String(text.dropFirst(Self.setupPrefix.count))),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = (json["key"] as? String).flatMap(Base64URL.decode),
              let shared = try? P256.Signing.PrivateKey(rawRepresentation: raw) else {
            return "Nothing to paste: choose Copy Setup on the other Mac first."
        }
        let list = (json["phones"]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { try? JSONDecoder().decode([Phone].self, from: $0) } ?? []
        if shared.rawRepresentation != key.rawRepresentation {
            key = shared
            defaults.set(Base64URL.encode(key.rawRepresentation), forKey: "phone.key")
            phones = []
        }
        for phone in list where !phones.contains(where: { $0.endpoint == phone.endpoint }) { phones.append(phone) }
        return nil
    }
}

extension PhoneCenter {
    /// The live status, sent every minute while jobs run, within 10 s when a job starts, waits,
    /// ends or fails, and once more when everything is done.
    func update(_ status: LiveStatus, busy: Bool) {
        guard live, !phones.isEmpty else { return }
        // A job just started waits for its first measured speed, so the page never shows it blank;
        // the minute's update still goes regardless.
        let changed = status.shape != lastShape && status.measured
        let since = Date().timeIntervalSince(lastLivePut)
        guard (changed && since >= Self.liveSoonest) || (busy && since >= Self.liveEvery) else { return }
        lastShape = status.shape
        putLive(status, force: false)
    }

    fileprivate func putLive(_ status: LiveStatus, force: Bool) {
        guard force || live, let url = URL(string: "\(relay)/live/\(liveChannel)"),
              let json = try? JSONEncoder().encode(status),
              let key = Base64URL.decode(liveKey), let sealed = try? RelayBox.sealLive(json, key: key) else { return }
        lastLivePut = Date()
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "PUT"
        request.setValue(liveWriteKey, forHTTPHeaderField: "x-write-key")
        request.setValue("text/plain", forHTTPHeaderField: "content-type")
        request.httpBody = Data(sealed.utf8)
        // A failed update is simply replaced by the next one, but the failure is shown in Settings.
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async { self?.relayAnswered(response, data: data, error: error, fine: [204]) }
        }.resume()
    }
}

extension PhoneCenter {
    /// Keeps track of whether the relay works. Notifications never use it, so only adding a
    /// phone by itself and live progress stop when it doesn't.
    fileprivate func relayAnswered(_ response: URLResponse?, data: Data?, error: Error?, fine: Set<Int>) {
        let status = (response as? HTTPURLResponse)?.statusCode
        let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let problem: String?
        if let status, fine.contains(status) {
            problem = nil
        } else if status == 429 && body.hasPrefix("Too often") {
            // The relay's own limit of one update per 5 s: it works.
            problem = nil
        } else if let status {
            problem = Self.relayReason(status: status, body: body)
        } else {
            problem = error.map { _ in "No answer: no internet, or the relay is down" } ?? "No answer"
        }
        guard let problem else {
            if relayProblem != nil { relayProblem = nil; relayDownSince = nil; relayAlerted = false }
            return
        }
        relayProblem = problem
        let since = relayDownSince ?? Date()
        relayDownSince = since
        if !relayAlerted, Date().timeIntervalSince(since) >= Self.relayAlertAfter {
            relayAlerted = true
            Notifier.post(id: "relay", title: "Phone relay not reachable",
                          body: "\(problem). Notifications still reach your phones; live progress and adding a phone by itself are paused.")
        }
    }

    static func relayReason(status: Int, body: String) -> String {
        switch status {
        case 429: return "Cloudflare's daily limit reached: back after midnight UTC"
        case 401, 403: return "The relay refused this Mac (\(status))"
        case 404: return "No relay at this address"
        default: return "The relay answered \(status)"
        }
    }
}
