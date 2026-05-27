import Cocoa
import WebKit
import CryptoKit

// Spotify Authorization Code flow with PKCE (no client secret), plus token
// persistence/refresh. The interactive step opens a small WKWebView pointed at
// accounts.spotify.com; we intercept the loopback redirect to capture the code
// (no local web server needed — the navigation to 127.0.0.1 is cancelled and
// its query string read directly).
final class SpotifyAuth: NSObject, WKNavigationDelegate {
    static let authorizeEndpoint = "https://accounts.spotify.com/authorize"
    static let tokenEndpoint = "https://accounts.spotify.com/api/token"
    static let redirectURI = "http://127.0.0.1:8888/callback"
    static let scopes = "streaming user-read-email user-read-private user-read-playback-state user-modify-playback-state playlist-read-private playlist-read-collaborative user-library-read"

    enum SpotifyError: LocalizedError {
        case noClientId, notAuthenticated, message(String)
        var errorDescription: String? {
            switch self {
            case .noClientId: return "No Spotify Client ID is set."
            case .notAuthenticated: return "Not connected to Spotify."
            case .message(let m): return m
            }
        }
    }

    private let file: URL
    private(set) var clientId: String
    private var accessToken: String?
    private var refreshToken: String?
    private var expiresAt: Date = .distantPast

    private var verifier = ""
    private var authWindow: NSWindow?
    private var authWebView: WKWebView?
    private var pendingCompletion: ((Result<String, Error>) -> Void)?

    var hasClientId: Bool { !clientId.isEmpty }
    var isAuthenticated: Bool { refreshToken != nil || accessToken != nil }

    init(supportDir: URL, clientId: String) {
        self.file = supportDir.appendingPathComponent("spotify.json")
        self.clientId = clientId
        super.init()
        load()
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: file),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if clientId.isEmpty, let c = o["clientId"] as? String { clientId = c }
        accessToken = o["accessToken"] as? String
        refreshToken = o["refreshToken"] as? String
        if let e = o["expiresAt"] as? Double { expiresAt = Date(timeIntervalSince1970: e) }
    }

    private func save() {
        var o: [String: Any] = ["clientId": clientId]
        if let a = accessToken { o["accessToken"] = a }
        if let r = refreshToken { o["refreshToken"] = r }
        o["expiresAt"] = expiresAt.timeIntervalSince1970
        if let data = try? JSONSerialization.data(withJSONObject: o) { try? data.write(to: file) }
    }

    func setClientId(_ id: String) {
        clientId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        save()
    }

    func clear() {
        accessToken = nil; refreshToken = nil; expiresAt = .distantPast
        save()
    }

    // MARK: - PKCE helpers

    private func base64url(_ d: Data) -> String {
        d.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    private func makeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64url(Data(bytes))
    }
    private func challenge(for verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    // MARK: - Public API

    // Returns a valid access token, refreshing silently if needed. Fails with
    // .notAuthenticated when there is nothing to refresh (caller should then
    // run interactiveAuth).
    func currentToken(_ completion: @escaping (Result<String, Error>) -> Void) {
        if let t = accessToken, Date() < expiresAt.addingTimeInterval(-60) {
            completion(.success(t)); return
        }
        guard refreshToken != nil else { completion(.failure(SpotifyError.notAuthenticated)); return }
        refresh(completion)
    }

    func interactiveAuth(completion: @escaping (Result<String, Error>) -> Void) {
        guard !clientId.isEmpty else { completion(.failure(SpotifyError.noClientId)); return }
        pendingCompletion = completion
        verifier = makeVerifier()
        var comps = URLComponents(string: Self.authorizeEndpoint)!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge(for: verifier)),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "show_dialog", value: "true"),
        ]

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()  // a clean login session each time
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 720), configuration: cfg)
        wv.navigationDelegate = self
        let win = NSWindow(contentRect: wv.frame,
                           styleMask: [.titled, .closable],
                           backing: .buffered, defer: false)
        win.title = "Connect to Spotify"
        win.contentView = wv
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        authWindow = win
        authWebView = wv
        wv.load(URLRequest(url: comps.url!))
    }

    private func closeAuthWindow() {
        authWindow?.orderOut(nil)
        authWindow = nil
        authWebView = nil
    }

    private func finish(_ result: Result<String, Error>) {
        let cb = pendingCompletion
        pendingCompletion = nil
        DispatchQueue.main.async {
            self.closeAuthWindow()
            cb?(result)
        }
    }

    // MARK: - Redirect interception

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, url.absoluteString.hasPrefix(Self.redirectURI) {
            decisionHandler(.cancel)
            handleRedirect(url)
            return
        }
        decisionHandler(.allow)
    }

    private func handleRedirect(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        if let code = items?.first(where: { $0.name == "code" })?.value {
            exchangeCode(code)
        } else {
            let msg = items?.first(where: { $0.name == "error" })?.value ?? "Authorization was cancelled."
            finish(.failure(SpotifyError.message(msg)))
        }
    }

    // MARK: - Token endpoint

    private func form(_ params: [String: String]) -> Data {
        params.map { k, v in
            let ev = v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v
            return "\(k)=\(ev)"
        }.joined(separator: "&").data(using: .utf8) ?? Data()
    }

    private func exchangeCode(_ code: String) {
        postToken([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientId,
            "code_verifier": verifier,
        ], completion: { self.finish($0) })
    }

    private func refresh(_ completion: @escaping (Result<String, Error>) -> Void) {
        guard let rt = refreshToken else { completion(.failure(SpotifyError.notAuthenticated)); return }
        postToken([
            "grant_type": "refresh_token",
            "refresh_token": rt,
            "client_id": clientId,
        ], completion: { result in DispatchQueue.main.async { completion(result) } })
    }

    private func postToken(_ params: [String: String],
                           completion: @escaping (Result<String, Error>) -> Void) {
        var req = URLRequest(url: URL(string: Self.tokenEndpoint)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form(params)
        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            guard let self = self else { return }
            if let err = err { completion(.failure(err)); return }
            guard let data = data,
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                completion(.failure(SpotifyError.message("Empty token response."))); return
            }
            if let access = o["access_token"] as? String {
                self.accessToken = access
                if let r = o["refresh_token"] as? String { self.refreshToken = r }
                let ttl = (o["expires_in"] as? Double) ?? 3600
                self.expiresAt = Date().addingTimeInterval(ttl)
                self.save()
                completion(.success(access))
            } else {
                let msg = (o["error_description"] as? String) ?? (o["error"] as? String) ?? "Token request failed."
                completion(.failure(SpotifyError.message(msg)))
            }
        }.resume()
    }
}
