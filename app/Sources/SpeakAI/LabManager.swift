import Cocoa

/// Starts Voice Lab (the recording / cloning page) on demand and opens it in the browser.
@MainActor
final class LabManager: ObservableObject {
    @Published private(set) var running = false
    private var process: Process?
    static let url = URL(string: "http://127.0.0.1:47620")!

    private func ping() async -> Bool {
        var r = URLRequest(url: Self.url.appendingPathComponent("api/status"), timeoutInterval: 0.8)
        r.httpMethod = "GET"
        if let (_, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 { return true }
        return false
    }

    func refresh() { Task { running = await ping() } }

    func open() {
        Task {
            if !(await ping()) {
                guard FileManager.default.isExecutableFile(atPath: Paths.python) else { return }
                try? FileManager.default.createDirectory(at: Paths.logDir, withIntermediateDirectories: true)
                let log = Paths.logDir.appendingPathComponent("voicelab.log")
                if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: Paths.python)
                p.arguments = ["-I", "-u", Paths.root + "/voicelab/server.py"]
                p.currentDirectoryURL = URL(fileURLWithPath: Paths.root)
                var env = ProcessInfo.processInfo.environment            // a login-item app has a bare PATH: add Homebrew (ffmpeg)
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
                p.environment = env
                if let fh = try? FileHandle(forWritingTo: log) { fh.seekToEndOfFile(); p.standardOutput = fh; p.standardError = fh }
                try? p.run(); process = p
                for _ in 0..<30 { if await ping() { break }; try? await Task.sleep(nanoseconds: 300_000_000) }
            }
            running = await ping()
            if ProcessInfo.processInfo.environment["SPEAKAI_NO_BROWSER"] != "1" { NSWorkspace.shared.open(Self.url) }   // (test hook)
        }
    }

    /// Stops the Lab whoever started it: asks it to quit (it also frees its voice engine), and terminates our own child as a backstop.
    func stop() {
        let mine = process; process = nil
        Task {
            var r = URLRequest(url: Self.url.appendingPathComponent("api/quit"), timeoutInterval: 3)
            r.httpMethod = "POST"
            r.setValue(Self.url.absoluteString, forHTTPHeaderField: "Origin")      // the Lab only accepts requests from its own origin
            _ = try? await URLSession.shared.data(for: r)
            try? await Task.sleep(nanoseconds: 900_000_000)
            if mine?.isRunning == true { mine?.terminate() }
            running = await ping()
        }
    }
}
