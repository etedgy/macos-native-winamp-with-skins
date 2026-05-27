import Foundation

// Manages a librespot child process. librespot logs in with our Spotify access
// token (token auth -> stored credentials cached under cacheDir, so it stays
// signed in after the token expires) and registers as a Spotify Connect device
// that decrypts and plays audio natively. WKWebView can't do Widevine, so this
// is how in-app Spotify playback actually works.
//
// Stage A: rodio backend -> plays straight to the system output.
// Stage B (pcm mode): pipe backend -> raw PCM is read off stdout and handed to
// onPCM for playback inside the WebView (EQ + visualizer).
final class Librespot {
    static let deviceName = "Winamp (macOS)"
    static let sampleRate = 44_100
    static let channels = 2

    private var process: Process?
    private let cacheDir: URL
    private let logURL: URL
    private var logHandle: FileHandle?

    // Stage B hook: called with interleaved S16LE PCM chunks when pcmMode is on.
    var onPCM: ((Data) -> Void)?
    var onStatus: ((String) -> Void)?
    var pcmMode = false

    var isRunning: Bool { process?.isRunning ?? false }

    init(supportDir: URL) {
        cacheDir = supportDir.appendingPathComponent("librespot-cache", isDirectory: true)
        logURL = supportDir.appendingPathComponent("librespot.log")
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    // Bundled helper first (self-contained .app), then common dev locations.
    private func resolveBinary() -> String? {
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "librespot")?.path,
           FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        for p in ["/opt/homebrew/bin/librespot", "/usr/local/bin/librespot"]
        where FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }

    func start(accessToken: String) {
        stop()
        guard let bin = resolveBinary() else {
            onStatus?("librespot not found — install it (brew install librespot)")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        var args = [
            "--name", Self.deviceName,
            "--access-token", accessToken,
            "--cache", cacheDir.path,
            "--bitrate", "320",
            "--device-type", "computer",
            "--initial-volume", "70",
        ]
        if pcmMode {
            args += ["--backend", "pipe", "--format", "S16"]
        } else {
            args += ["--backend", "rodio"]
        }
        proc.arguments = args

        // librespot logs to stderr; scan it for status and tee it to the log file.
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: logURL)
        let errPipe = Pipe()
        proc.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            try? self?.logHandle?.write(contentsOf: d)
            if let s = String(data: d, encoding: .utf8) { self?.scanStatus(s) }
        }

        if pcmMode {
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let d = h.availableData
                if !d.isEmpty { self?.onPCM?(d) }
            }
        } else {
            // No PCM consumer in rodio mode — discard stdout so the child never blocks.
            proc.standardOutput = FileHandle.nullDevice
        }

        proc.terminationHandler = { [weak self] _ in
            self?.cleanupPipes()
        }

        do {
            try proc.run()
            process = proc
            onStatus?("Starting Spotify engine…")
        } catch {
            onStatus?("Failed to start librespot: \(error.localizedDescription)")
        }
    }

    private func scanStatus(_ s: String) {
        if s.contains("Authenticated as") { onStatus?("Spotify engine ready") }
        else if s.localizedCaseInsensitiveContains("Bad credentials")
                 || s.localizedCaseInsensitiveContains("authentication failed") {
            onStatus?("Spotify auth failed — reconnect")
        }
    }

    private func cleanupPipes() {
        if let p = process?.standardError as? Pipe { p.fileHandleForReading.readabilityHandler = nil }
        if let p = process?.standardOutput as? Pipe { p.fileHandleForReading.readabilityHandler = nil }
        try? logHandle?.close()
        logHandle = nil
    }

    func stop() {
        guard let proc = process else { return }
        cleanupPipes()
        if proc.isRunning { proc.terminate() }
        process = nil
    }
}
