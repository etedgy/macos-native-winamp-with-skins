import Cocoa
import WebKit
import UniformTypeIdentifiers

// Serves bundled web assets, local audio files, and skins to the WKWebView
// over a private "winamp://app/..." origin so there are no CORS issues.
final class SchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "winamp"
    let webRoot: URL
    let skinsRoot: URL

    private var audioFiles: [String: URL] = [:]
    private var skinFiles: [String: URL] = [:]
    private var nextId = 0
    private let lock = NSLock()
    private var active = Set<ObjectIdentifier>()

    init(webRoot: URL, skinsRoot: URL) {
        self.webRoot = webRoot
        self.skinsRoot = skinsRoot
    }

    func registerAudio(_ url: URL) -> String {
        lock.lock(); defer { lock.unlock() }
        nextId += 1; let id = "\(nextId)"; audioFiles[id] = url; return id
    }
    func registerSkin(_ url: URL) -> String {
        lock.lock(); defer { lock.unlock() }
        nextId += 1; let id = "\(nextId)"; skinFiles[id] = url; return id
    }

    private func mime(for ext: String) -> String {
        switch ext.lowercased() {
        case "mp3": return "audio/mpeg"
        case "m4a", "aac", "mp4": return "audio/mp4"
        case "wav": return "audio/wav"
        case "aif", "aiff": return "audio/aiff"
        case "flac": return "audio/flac"
        case "ogg", "oga": return "audio/ogg"
        case "opus": return "audio/opus"
        case "js": return "application/javascript"
        case "html": return "text/html"
        case "wsz", "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let oid = ObjectIdentifier(task)
        lock.lock(); active.insert(oid); lock.unlock()
        guard let url = task.request.url else { fail(task, oid); return }
        let path = url.path

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fileURL: URL?
            if path.hasPrefix("/audio/") {
                let id = String(path.dropFirst("/audio/".count))
                self.lock.lock(); fileURL = self.audioFiles[id]; self.lock.unlock()
            } else if path.hasPrefix("/skin/") {
                let id = String(path.dropFirst("/skin/".count))
                self.lock.lock(); fileURL = self.skinFiles[id]; self.lock.unlock()
            } else if path.hasPrefix("/skins/") {
                fileURL = self.skinsRoot.appendingPathComponent(String(path.dropFirst("/skins/".count)))
            } else {
                let name = (path == "/" || path.isEmpty) ? "index.html" : String(path.dropFirst())
                fileURL = self.webRoot.appendingPathComponent(name)
            }
            guard let f = fileURL, let data = try? Data(contentsOf: f) else { self.fail(task, oid); return }
            let headers = [
                "Content-Type": self.mime(for: f.pathExtension),
                "Content-Length": "\(data.count)",
                "Access-Control-Allow-Origin": "*",
                "Cache-Control": "no-cache",
            ]
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            self.respond(task, oid, resp, data)
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock(); active.remove(ObjectIdentifier(task)); lock.unlock()
    }
    private func isActive(_ oid: ObjectIdentifier) -> Bool {
        lock.lock(); defer { lock.unlock() }; return active.contains(oid)
    }
    private func respond(_ task: WKURLSchemeTask, _ oid: ObjectIdentifier, _ resp: URLResponse, _ data: Data) {
        DispatchQueue.main.async {
            guard self.isActive(oid) else { return }
            task.didReceive(resp); task.didReceive(data); task.didFinish()
            self.lock.lock(); self.active.remove(oid); self.lock.unlock()
        }
    }
    private func fail(_ task: WKURLSchemeTask, _ oid: ObjectIdentifier) {
        DispatchQueue.main.async {
            guard self.isActive(oid) else { return }
            task.didFailWithError(NSError(domain: "winamp", code: 404))
            self.lock.lock(); self.active.remove(oid); self.lock.unlock()
        }
    }
}

// Borderless window must opt in to becoming key/main.
final class CanvasWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // A fully transparent window is otherwise reported as non-visible, which
    // makes WebKit mark the page hidden and pause requestAnimationFrame
    // (freezing the visualizer/clock). Force "visible" so rAF keeps running.
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

// Register clicks even when the app isn't frontmost.
final class CanvasWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandler, WKUIDelegate, WKDownloadDelegate {
    var window: CanvasWindow!
    var webView: CanvasWebView!
    var handler: SchemeHandler!
    var didPlayFirst = false
    private var playlistURLs: [URL] = []   // real file paths, for native playlist save/load
    private var webReady = false
    private var pendingJS: [String] = []   // JS queued until the webview finishes loading
    private var pendingOpenURLs: [URL] = [] // files opened before the app finished launching
    private var magFactor: CGFloat = 1.0    // 1x normal, 2x "double size"
    private let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Winamp", isDirectory: true)
    private var liveState: [String: Any] = [:]  // latest eq/volume/balance/index/position from JS
    private var spotify: SpotifyAuth!
    private var librespot: Librespot!
    private var spotifyNowPlayingItem: NSMenuItem?
    private var savedState: [String: Any]?
    private var didRestore = false
    private var launchedWithFile = false
    private static let audioExts: Set<String> = ["mp3","m4a","aac","mp4","wav","aif","aiff","flac","ogg","oga","opus","wma"]

    // Rects (page/top-left CSS px == points at 1x) where clicks should land.
    private var contentRects: [NSRect] = []
    private var pollTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let res = Bundle.main.resourceURL!
        let webRoot = res.appendingPathComponent("web")
        let skinsRoot = res.appendingPathComponent("skins")
        handler = SchemeHandler(webRoot: webRoot, skinsRoot: skinsRoot)

        let envClientId = (ProcessInfo.processInfo.environment["SPOTIFY_CLIENT_ID"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        spotify = SpotifyAuth(supportDir: supportDir, clientId: envClientId)
        librespot = Librespot(supportDir: supportDir)
        librespot.onStatus = { [weak self] status in
            DispatchQueue.main.async { self?.spotifyNowPlayingItem?.title = status }
        }

        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(handler, forURLScheme: SchemeHandler.scheme)
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(self, name: "rects")
        config.userContentController.add(self, name: "quit")
        config.userContentController.add(self, name: "savePlaylist")
        config.userContentController.add(self, name: "loadPlaylist")
        config.userContentController.add(self, name: "newPlaylist")
        config.userContentController.add(self, name: "state")
        config.userContentController.add(self, name: "spotifyToken")
        config.userContentController.add(self, name: "spotifyState")

        try? FileManager.default.createDirectory(at: supportDir.appendingPathComponent("Skins"),
                                                 withIntermediateDirectories: true)
        savedState = loadState()
        if let ds = savedState?["doubleSize"] as? Bool, ds { magFactor = 2.0 }

        let screenFrame = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame

        window = CanvasWindow(contentRect: screenFrame,
                              styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .normal
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.ignoresMouseEvents = true  // start click-through; rects switch it on

        webView = CanvasWebView(frame: NSRect(origin: .zero, size: screenFrame.size), configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")  // transparent webview
        webView.layer?.backgroundColor = NSColor.clear.cgColor

        window.contentView = webView
        window.setFrame(screenFrame, display: true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        buildMenu()

        let start = URL(string: "\(SchemeHandler.scheme)://app/index.html")!
        webView.load(URLRequest(url: start))

        // Poll cursor to flip click-through depending on whether it's over a Winamp window.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.updateClickThrough()
        }
        RunLoop.main.add(pollTimer!, forMode: .common)

        // Files opened during cold launch (before handler/webView existed) are processed now.
        if !pendingOpenURLs.isEmpty {
            let u = pendingOpenURLs; pendingOpenURLs = []
            ingest(u, forcePlay: true)
        }
    }

    private func updateClickThrough() {
        guard let win = window else { return }
        // Never flip mid-press: keeps window drags from being interrupted.
        if NSEvent.pressedMouseButtons != 0 { return }
        let f = win.frame
        let mouse = NSEvent.mouseLocation                 // screen coords, bottom-left origin
        let px = mouse.x - f.origin.x                      // from window left
        let pyTop = (f.origin.y + f.height) - mouse.y      // from window top
        // Rects are CSS px; the view is visually scaled by magFactor from the top-left.
        let p = NSPoint(x: px / magFactor, y: pyTop / magFactor)
        var over = false
        for r in contentRects {
            if p.x >= r.minX && p.x <= r.maxX && p.y >= r.minY && p.y <= r.maxY { over = true; break }
        }
        if win.ignoresMouseEvents == over { win.ignoresMouseEvents = !over }
    }

    // MARK: - JS messages

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "quit":
            NSApp.terminate(nil)
        case "savePlaylist":
            writePlaylist(defaultName: "playlist.m3u")
        case "loadPlaylist":
            openPlaylist()
        case "newPlaylist":
            playlistURLs.removeAll()
        case "state":
            if let dict = message.body as? [String: Any] { liveState = dict; saveState() }
        case "spotifyToken":
            // The Web Playback SDK's getOAuthToken callback asks for a fresh token.
            spotify.currentToken { [weak self] result in
                DispatchQueue.main.async {
                    if case .success(let t) = result {
                        self?.js("window.__spotifyDeliverToken(\(Self.jsString(t)))")
                    } else {
                        self?.js("window.__spotifyDeliverToken(null)")
                    }
                }
            }
        case "spotifyState":
            updateSpotifyNowPlaying(message.body as? [String: Any])
        case "rects":
            guard let arr = message.body as? [[String: Any]] else { return }
            var rs: [NSRect] = []
            for d in arr {
                if let x = d["x"] as? Double, let y = d["y"] as? Double,
                   let w = d["w"] as? Double, let h = d["h"] as? Double {
                    rs.append(NSRect(x: x, y: y, width: w, height: h))
                }
            }
            contentRects = rs
        default: break
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        applyMagnification()
        webReady = true
        let queued = pendingJS; pendingJS = []
        queued.forEach { js($0) }
        restoreIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) { librespot?.stop(); saveState() }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    // macOS opens files via this when Winamp is the default player / "Open With" / double-click.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty else { return }
        // On cold launch this can fire before applicationDidFinishLaunching sets up
        // handler/webView — queue and let didFinishLaunching process it (avoids a crash).
        launchedWithFile = true
        guard handler != nil else { pendingOpenURLs.append(contentsOf: files); return }
        ingest(files, forcePlay: true)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Native file ingest
    //
    // Every file picker (eject, playlist ADD/LOAD, "Open With", menus) is handled
    // here. Webamp's in-page file ingest is unreliable under WKWebView, so we read
    // the real files natively and feed them through the JS hooks (fetch->blob->play).

    private func emit(_ script: String) {
        if webReady { js(script) } else { pendingJS.append(script) }
    }

    private func escapedJSON(_ obj: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    // MARK: - Session persistence (~/Library/Application Support/Winamp/state.json)

    private func loadState() -> [String: Any]? {
        guard let data = try? Data(contentsOf: supportDir.appendingPathComponent("state.json")),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return obj
    }

    private func saveState() {
        guard handler != nil else { return }
        var out = liveState                                   // eq/volume/balance/currentIndex/position from JS
        out["doubleSize"] = (magFactor == 2.0)
        out["playlist"] = playlistURLs.map { $0.path }
        if let data = try? JSONSerialization.data(withJSONObject: out) {
            try? data.write(to: supportDir.appendingPathComponent("state.json"))
        }
    }

    private func restoreIfNeeded() {
        guard !didRestore else { return }
        didRestore = true
        guard let st = savedState else { return }
        var settings: [String: Any] = [:]
        if let eq = st["eq"] { settings["eq"] = eq }
        if let v = st["volume"] { settings["volume"] = v }
        if let b = st["balance"] { settings["balance"] = b }
        let settingsJSON = escapedJSON(settings) ?? "null"

        // If launched by opening a file, that file is already playing — only restore settings.
        if launchedWithFile {
            js("window.nativeRestore('[]','\(settingsJSON)',-1,0);")
            return
        }
        var urls: [URL] = []
        if let paths = st["playlist"] as? [String] {
            urls = paths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        }
        playlistURLs = urls
        if !urls.isEmpty { didPlayFirst = true }
        let index = (st["currentIndex"] as? Int) ?? -1
        let position = (st["position"] as? Double) ?? 0
        let tracksJSON = urls.isEmpty ? "[]" : (jsTracks(urls) ?? "[]")
        js("window.nativeRestore('\(tracksJSON)','\(settingsJSON)',\(index),\(position));")
    }

    private func jsTracks(_ urls: [URL]) -> String? {
        let dicts: [[String: String]] = urls.map { url in
            let id = handler.registerAudio(url)
            return ["url": "\(SchemeHandler.scheme)://app/audio/\(id)",
                    "title": url.deletingPathExtension().lastPathComponent, "artist": ""]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dicts),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    // replace=true loads these as a fresh playlist and plays; false appends.
    private func addAudio(_ urls: [URL], replace: Bool) {
        guard !urls.isEmpty, let esc = jsTracks(urls) else { return }
        if replace { playlistURLs = urls } else { playlistURLs.append(contentsOf: urls) }
        didPlayFirst = true
        emit("window.\(replace ? "nativeLoadAndPlay" : "nativeAppendTracks")('\(esc)');")
    }

    private func parseM3U(_ url: URL) -> [URL] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let baseDir = url.deletingLastPathComponent()
        var out: [URL] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let f = line.hasPrefix("/") ? URL(fileURLWithPath: line) : baseDir.appendingPathComponent(line)
            if FileManager.default.fileExists(atPath: f.path) { out.append(f) }
        }
        return out
    }

    private func audioFiles(in dir: URL) -> [URL] {
        var out: [URL] = []
        if let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
            for case let f as URL in en where Self.audioExts.contains(f.pathExtension.lowercased()) { out.append(f) }
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    // Classify picked URLs (files / folders / playlists / skins) and act.
    // forcePlay: treat as "play this now" (replace). Loading a playlist file always replaces.
    private func ingest(_ urls: [URL], forcePlay: Bool) {
        var audio: [URL] = []
        var fromPlaylist = false
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            let ext = url.pathExtension.lowercased()
            if isDir.boolValue { audio.append(contentsOf: audioFiles(in: url)) }
            else if ext == "wsz" || ext == "zip" {
                let id = handler.registerSkin(url)
                emit("window.nativeLoadSkin('\(SchemeHandler.scheme)://app/skin/\(id)');")
            }
            else if ext == "m3u" || ext == "m3u8" || ext == "pls" { audio.append(contentsOf: parseM3U(url)); fromPlaylist = true }
            else if Self.audioExts.contains(ext) { audio.append(url) }
        }
        addAudio(audio, replace: forcePlay || fromPlaylist || !didPlayFirst)
    }

    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true       // supports the playlist "Add dir"
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] resp in
            completionHandler(nil)               // cancel Webamp's own input; we add natively
            guard let self = self, resp == .OK else { return }
            self.ingest(panel.urls, forcePlay: false)
        }
    }

    // MARK: - Playlist save (native, real file paths)

    private func writePlaylist(defaultName: String) {
        guard !playlistURLs.isEmpty else {
            let a = NSAlert(); a.messageText = "Playlist is empty"
            a.informativeText = "Add some songs first (eject, or the playlist ADD button)."
            a.runModal(); return
        }
        let panel = NSSavePanel()
        if #available(macOS 11.0, *) { panel.allowedContentTypes = [UTType(filenameExtension: "m3u") ?? .plainText] }
        panel.nameFieldStringValue = defaultName
        panel.begin { [weak self] resp in
            guard let self = self, resp == .OK, let url = panel.url else { return }
            let lines = ["#EXTM3U"] + self.playlistURLs.map { $0.path }
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Downloads (in-skin "Save list" produces blob: URLs; substitute a real .m3u)

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if #available(macOS 11.3, *), navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
        } else {
            decisionHandler(.allow, preferences)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let name = suggestedFilename.isEmpty ? "playlist.m3u" : suggestedFilename
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "m3u" || ext == "m3u8" || ext == "pls" {
            completionHandler(nil)               // cancel the (useless blob-URL) download
            DispatchQueue.main.async { [weak self] in self?.writePlaylist(defaultName: name) }
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { completionHandler(nil); return }
            try? FileManager.default.removeItem(at: url)
            completionHandler(url)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        NSLog("download failed: \(error)")
    }

    // MARK: - Menu

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Winamp", action: nil, keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Winamp", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem(); main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Open Songs\u{2026}", action: #selector(openFiles), keyEquivalent: "o")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Open Playlist\u{2026}", action: #selector(openPlaylist), keyEquivalent: "l")
        fileMenu.addItem(withTitle: "Save Playlist\u{2026}", action: #selector(savePlaylist), keyEquivalent: "s")
        fileItem.submenu = fileMenu

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        let ds = NSMenuItem(title: "Double Size", action: #selector(toggleDoubleSize(_:)), keyEquivalent: "d")
        ds.target = self
        viewMenu.addItem(ds)
        viewItem.submenu = viewMenu

        let skinItem = NSMenuItem(); main.addItem(skinItem)
        let skinMenu = NSMenu(title: "Skins")
        skinMenu.addItem(withTitle: "Classic (built-in)", action: #selector(classicSkin), keyEquivalent: "")
        skinMenu.addItem(.separator())
        var skinURLs: [URL] = []
        for dir in [handler.skinsRoot, supportDir.appendingPathComponent("Skins")] {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            skinURLs.append(contentsOf: files.filter { $0.pathExtension.lowercased() == "wsz" })
        }
        // De-dupe by filename so a skin present in both the bundle and the user folder shows once.
        var seenSkins = Set<String>()
        skinURLs = skinURLs.filter { seenSkins.insert($0.lastPathComponent.lowercased()).inserted }
        let sorted = skinURLs.sorted { prettySkinName($0).localizedStandardCompare(prettySkinName($1)) == .orderedAscending }
        // Group into alphabetical submenus so a large library stays navigable.
        var groups: [String: [URL]] = [:]
        for f in sorted {
            let first = prettySkinName(f).first.map { String($0).uppercased() } ?? "#"
            let key = first.range(of: "^[A-Z]$", options: .regularExpression) != nil ? first : "#"
            groups[key, default: []].append(f)
        }
        func addSkinItem(_ menu: NSMenu, _ f: URL) {
            let item = NSMenuItem(title: prettySkinName(f), action: #selector(applyBundledSkin(_:)), keyEquivalent: "")
            item.representedObject = f.path
            item.target = self
            menu.addItem(item)
        }
        if sorted.count <= 25 {
            for f in sorted { addSkinItem(skinMenu, f) }
        } else {
            let keys = (groups["#"] != nil ? ["#"] : []) + (65...90).map { String(UnicodeScalar($0)!) }.filter { groups[$0] != nil }
            for key in keys {
                let sub = NSMenu(title: key)
                for f in groups[key]! { addSkinItem(sub, f) }
                let groupItem = NSMenuItem(title: "\(key)  (\(groups[key]!.count))", action: nil, keyEquivalent: "")
                groupItem.submenu = sub
                skinMenu.addItem(groupItem)
            }
        }
        skinMenu.addItem(.separator())
        skinMenu.addItem(withTitle: "Open Skins Folder", action: #selector(openSkinsFolder), keyEquivalent: "")
        skinMenu.addItem(withTitle: "Load Skin (.wsz)\u{2026}", action: #selector(loadSkinFile), keyEquivalent: "k")
        skinItem.submenu = skinMenu

        let spotifyItem = NSMenuItem(); main.addItem(spotifyItem)
        let spotifyMenu = NSMenu(title: "Spotify")
        let connect = NSMenuItem(title: "Connect to Spotify\u{2026}", action: #selector(spotifyConnect), keyEquivalent: "")
        connect.target = self
        spotifyMenu.addItem(connect)
        let disconnect = NSMenuItem(title: "Disconnect", action: #selector(spotifyDisconnect), keyEquivalent: "")
        disconnect.target = self
        spotifyMenu.addItem(disconnect)
        spotifyMenu.addItem(.separator())
        let nowPlaying = NSMenuItem(title: "Not playing", action: nil, keyEquivalent: "")
        nowPlaying.isEnabled = false
        spotifyMenu.addItem(nowPlaying)
        spotifyNowPlayingItem = nowPlaying
        spotifyMenu.addItem(.separator())
        let setId = NSMenuItem(title: "Set Client ID\u{2026}", action: #selector(spotifySetClientId), keyEquivalent: "")
        setId.target = self
        spotifyMenu.addItem(setId)
        spotifyItem.submenu = spotifyMenu

        NSApp.mainMenu = main
    }

    // MARK: - Spotify

    private static func jsString(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s])
        if let data = data, let arr = String(data: data, encoding: .utf8) {
            return String(arr.dropFirst().dropLast())   // strip the [ ] of a 1-element array
        }
        return "\"\""
    }

    @objc func spotifyConnect() {
        guard spotify.hasClientId else { promptForClientId { ok in if ok { self.spotifyConnect() } }; return }
        spotify.currentToken { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let token):
                    self.onSpotifyToken(token)
                case .failure:
                    self.spotify.interactiveAuth { r in
                        DispatchQueue.main.async {
                            switch r {
                            case .success(let token): self.onSpotifyToken(token)
                            case .failure(let e): self.showSpotifyError(e)
                            }
                        }
                    }
                }
            }
        }
    }

    private func onSpotifyToken(_ token: String) {
        librespot.start(accessToken: token)   // native playback device
        emit("window.nativeSpotifyConnect(\(Self.jsString(token)), \(Self.jsString(Librespot.deviceName)))")
    }

    @objc func spotifyDisconnect() {
        librespot.stop()
        spotify.clear()
        emit("window.nativeSpotifyDisconnect()")
        spotifyNowPlayingItem?.title = "Not playing"
    }

    @objc func spotifySetClientId() { promptForClientId { _ in } }

    private func promptForClientId(_ done: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Spotify Client ID"
        alert.informativeText = "Paste the Client ID from your Spotify Developer app. "
            + "Add this redirect URI to that app: \(SpotifyAuth.redirectURI)\n"
            + "Spotify playback requires a Premium account."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = spotify.clientId
        field.placeholderString = "e.g. 0a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d"
        alert.accessoryView = field
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            let id = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty { done(false); return }
            spotify.setClientId(id)
            done(true)
        } else {
            done(false)
        }
    }

    private func showSpotifyError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Spotify"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func updateSpotifyNowPlaying(_ body: [String: Any]?) {
        guard let body = body else { return }
        if let title = body["title"] as? String, !title.isEmpty {
            let artist = (body["artist"] as? String) ?? ""
            let paused = (body["paused"] as? Bool) ?? false
            let prefix = paused ? "\u{23F8} " : "\u{266A} "
            spotifyNowPlayingItem?.title = prefix + (artist.isEmpty ? title : "\(artist) \u{2013} \(title)")
        } else if let status = body["status"] as? String {
            spotifyNowPlayingItem?.title = status
        }
    }

    @objc func openSkinsFolder() {
        let dir = supportDir.appendingPathComponent("Skins")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func prettySkinName(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
    }

    private func applyMagnification() { webView.setMagnification(magFactor, centeredAt: .zero) }

    @objc func toggleDoubleSize(_ sender: NSMenuItem) {
        magFactor = (magFactor == 1.0) ? 2.0 : 1.0
        applyMagnification()
        sender.state = (magFactor == 2.0) ? .on : .off
    }

    @objc func applyBundledSkin(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        let id = handler.registerSkin(URL(fileURLWithPath: path))
        emit("window.nativeLoadSkin('\(SchemeHandler.scheme)://app/skin/\(id)');")
    }

    private func js(_ script: String) { webView.evaluateJavaScript(script, completionHandler: nil) }

    @objc func openFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        if #available(macOS 11.0, *) { panel.allowedContentTypes = [.audio, .folder] }
        panel.begin { [weak self] resp in
            guard let self = self, resp == .OK else { return }
            self.ingest(panel.urls, forcePlay: false)
        }
    }

    @objc func savePlaylist() { writePlaylist(defaultName: "playlist.m3u") }

    @objc func openPlaylist() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [UTType(filenameExtension: "m3u") ?? .plainText,
                                         UTType(filenameExtension: "m3u8") ?? .plainText,
                                         UTType(filenameExtension: "pls") ?? .plainText]
        }
        panel.begin { [weak self] resp in
            guard let self = self, resp == .OK, let url = panel.url else { return }
            self.addAudio(self.parseM3U(url), replace: true)
        }
    }

    @objc func classicSkin() { emit("window.nativeLoadSkin('\(SchemeHandler.scheme)://app/skins/base-2.91.wsz');") }
    @objc func loadSkinFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [UTType(filenameExtension: "wsz") ?? .zip, .zip]
        }
        panel.begin { [weak self] resp in
            guard let self = self, resp == .OK, let url = panel.url else { return }
            let id = self.handler.registerSkin(url)
            self.emit("window.nativeLoadSkin('\(SchemeHandler.scheme)://app/skin/\(id)');")
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
