import CryptoKit
import Foundation

/// A URLSession whose only server-trust decision is a pinned certificate digest.
///
/// With a fingerprint configured the self-signed NAS certificate needs no
/// keychain install: the digest *is* the trust anchor. With an empty
/// fingerprint, system trust evaluation applies (cert installed and trusted).
final class PinnedSession: NSObject, URLSessionDelegate, @unchecked Sendable {
    private var session: URLSession!
    private var lock = NSLock()
    private var expected = ""

    var fingerprint: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return expected
        }
        set {
            lock.lock()
            expected = PinnedSession.normalize(newValue)
            lock.unlock()
        }
    }

    init(fingerprint: String) {
        super.init()
        expected = PinnedSession.normalize(fingerprint)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 600
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func dataTask(
        with request: URLRequest,
        completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void
    ) -> URLSessionDataTask {
        session.dataTask(with: request, completionHandler: completionHandler)
    }

    /// `AA:BB:…` and `aabb…` are the same pin.
    static func normalize(_ value: String) -> String {
        value.lowercased().filter(\.isHexDigit)
    }

    static func digest(of certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let pin = fingerprint
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              !pin.isEmpty,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let digest = PinnedSession.digest(of: leaf)
        if digest == pin {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            favLog("tls: certificate \(digest) does not match pinned \(pin)")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
