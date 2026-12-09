import Foundation
import CryptoKit

/// Base64 without padding, with "-" and "_", as Web Push writes keys.
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var base = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        return Data(base64Encoded: base)
    }
}

/// A phone that turned notifications on in the DIT Monitor page: where its browser's push service
/// takes messages for it, and the keys that only it can decrypt them with.
struct Phone: Codable, Equatable, Identifiable {
    var endpoint: String
    var p256dh: String
    var auth: String
    var device: String
    var added: Date
    /// The push service said this phone is gone, as when its Home Screen icon was deleted.
    var unreachable = false

    var id: String { endpoint }

    /// What the page's Copy button gives: {"v":1,"k":<the Mac's key>,"device":"iPhone",
    /// "endpoint":…,"keys":{"p256dh":…,"auth":…}}. nil when it isn't one, or it was made for
    /// another Mac's key and could never be sent to from this one.
    static func parse(_ text: String, expectedKey: String, now: Date = Date()) -> Phone? {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let endpoint = json["endpoint"] as? String, let url = URL(string: endpoint), url.scheme == "https",
              let keys = json["keys"] as? [String: Any],
              let p256dh = keys["p256dh"] as? String, let auth = keys["auth"] as? String,
              let point = Base64URL.decode(p256dh), point.count == 65,
              (try? P256.KeyAgreement.PublicKey(x963Representation: point)) != nil,
              Base64URL.decode(auth)?.count == 16 else { return nil }
        if let key = json["k"] as? String, key != expectedKey { return nil }
        let device = (json["device"] as? String).map { String($0.prefix(40)) } ?? "Phone"
        return Phone(endpoint: endpoint, p256dh: p256dh, auth: auth, device: device.isEmpty ? "Phone" : device, added: now)
    }
}

/// Web Push as the Mac sends it, with no server of its own: the message is encrypted for the
/// phone (RFC 8291) and the request signed with the Mac's key (VAPID, RFC 8292), then handed to
/// the phone's push service (Apple's for an iPhone).
enum WebPush {
    static let recordSize: UInt32 = 4096
    /// Apple asks for a contact: the project's page, rather than anyone's email.
    static let subject = "https://github.com/Briantoma/DITMonitor"

    enum Failure: Error { case badKey }

    /// The body to send: salt, record size, the one-off public key, then the sealed message.
    static func encrypt(_ plaintext: Data, p256dh: Data, auth: Data,
                        ephemeral: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey(),
                        salt: Data = randomBytes(16)) throws -> Data {
        guard let receiver = try? P256.KeyAgreement.PublicKey(x963Representation: p256dh) else { throw Failure.badKey }
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: receiver).withUnsafeBytes { Data($0) }
        let senderKey = ephemeral.publicKey.x963Representation
        let prkKey = hmac(key: auth, shared)
        let ikm = hmac(key: prkKey, Data("WebPush: info".utf8) + [0] + p256dh + senderKey + [1])
        let prk = hmac(key: salt, ikm)
        let cek = hmac(key: prk, Data("Content-Encoding: aes128gcm".utf8) + [0, 1]).prefix(16)
        let nonce = hmac(key: prk, Data("Content-Encoding: nonce".utf8) + [0, 1]).prefix(12)
        // One record, ended by the 0x02 delimiter.
        let sealed = try AES.GCM.seal(plaintext + [2], using: SymmetricKey(data: cek), nonce: AES.GCM.Nonce(data: nonce))
        var header = salt
        withUnsafeBytes(of: recordSize.bigEndian) { header.append(contentsOf: $0) }
        header.append(UInt8(senderKey.count))
        header.append(senderKey)
        return header + sealed.ciphertext + sealed.tag
    }

    /// "vapid t=<signed token>, k=<the Mac's public key>", valid for 12 hours.
    static func authorization(endpoint: URL, key: P256.Signing.PrivateKey, now: Date = Date()) throws -> String {
        let audience = "\(endpoint.scheme ?? "https")://\(endpoint.host ?? "")"
        let header = Base64URL.encode(Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8))
        let claims: [String: Any] = ["aud": audience, "exp": Int(now.timeIntervalSince1970) + 12 * 3600, "sub": subject]
        let payload = Base64URL.encode(try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]))
        let signed = "\(header).\(payload)"
        let signature = try key.signature(for: Data(signed.utf8)).rawRepresentation
        return "vapid t=\(signed).\(Base64URL.encode(signature)), k=\(publicKey(of: key))"
    }

    static func publicKey(of key: P256.Signing.PrivateKey) -> String { Base64URL.encode(key.publicKey.x963Representation) }

    /// The request for one message. `ttl` is how long the push service keeps it for a phone that is off.
    static func request(to phone: Phone, payload: Data, key: P256.Signing.PrivateKey, urgent: Bool,
                        ttl: Int = 3600, now: Date = Date()) throws -> URLRequest {
        guard let url = URL(string: phone.endpoint), let p256dh = Base64URL.decode(phone.p256dh),
              let auth = Base64URL.decode(phone.auth) else { throw Failure.badKey }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = try encrypt(payload, p256dh: p256dh, auth: auth)
        request.setValue(try authorization(endpoint: url, key: key, now: now), forHTTPHeaderField: "Authorization")
        request.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(ttl), forHTTPHeaderField: "TTL")
        request.setValue(urgent ? "high" : "normal", forHTTPHeaderField: "Urgency")
        return request
    }

    static func randomBytes(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    private static func hmac(key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }
}
