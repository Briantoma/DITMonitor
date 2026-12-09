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

    private var key: P256.Signing.PrivateKey
    private var outbox: [(message: PhoneMessage, phone: String, nextTry: Date)] = []
    private var timer: Timer?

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
    }

    var publicKey: String { WebPush.publicKey(of: key) }
    var shownMacName: String { macName.isEmpty ? (Host.current().localizedName ?? "Mac") : macName }
    var isPaused: Bool { !sending }

    /// The page, told this Mac's public key, which it needs to turn notifications on, and its name
    /// for the Home Screen icon. The name goes after "#", which browsers never send to the server.
    var pageURL: URL {
        var parts = URLComponents(string: Self.page)!
        parts.queryItems = [URLQueryItem(name: "k", value: publicKey)]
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
    func addFromClipboard() -> String? {
        guard let text = NSPasteboard.general.string(forType: .string) else {
            return "Nothing to paste: tap Copy on the phone first."
        }
        if text.contains(#""k""#), !text.contains(publicKey) {
            return "That was set up with another Mac's code. Scan this Mac's QR code on the phone, then copy again."
        }
        guard let phone = Phone.parse(text, expectedKey: publicKey) else {
            return "That isn't what the DIT Monitor page copies. Tap Copy on the phone, then paste again."
        }
        phones.removeAll { $0.endpoint == phone.endpoint }
        phones.append(phone)
        return nil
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
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let request = try? WebPush.request(to: phone, payload: data, key: key, urgent: message.urgent) else { return }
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
