import Foundation
import Darwin

/// Memory footprint of a process as macOS counts it (Activity Monitor's "Memory": GPU buffers included).
func footprintMB(pid: pid_t) -> Double? {
    var info = rusage_info_v2()
    let r = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
    }
    return r == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : nil
}

/// Launches / supervises the Python inference server and talks to it over localhost HTTP.
final class ServerManager: ObservableObject {
    enum Status { case stopped, starting, running, failed(String) }
    @Published private(set) var status: Status = .stopped
    @Published private(set) var sttLoaded = false
    @Published private(set) var llmLoaded = false
    @Published private(set) var serverMB: Double = 0   // Python voice engine, as macOS counts it
    @Published private(set) var appMB: Double = 0      // the menu-bar app itself
    @Published private(set) var sttMB = 0              // speech model's share (reported by the server)
    @Published private(set) var llmMB = 0              // cleanup model's share
    @Published private(set) var vocalLoaded = false    // natural-reading LLM in memory (possibly shared with the cleanup model)
    @Published private(set) var vocalMB = 0            // 0 when shared
    @Published private(set) var ttsLoaded = false      // cloned-voice engine (Ming) in memory?
    @Published private(set) var ttsMB = 0

    private var process: Process?
    private var wantRunning = false
    private var healthTimer: Timer?
    private var restartDelay: TimeInterval = 1
    private let settings: SettingsStore

    init(settings: SettingsStore) { self.settings = settings }

    private var port: Int { settings.config.port }

    // MARK: lifecycle
    func start() {
        wantRunning = true
        guard process?.isRunning != true else { return }
        status = .starting
        Task { await self.launch() }
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { await self?.pollHealth() }
        }
    }

    func stop() {
        wantRunning = false
        healthTimer?.invalidate(); healthTimer = nil
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        status = .stopped; sttLoaded = false; llmLoaded = false
        serverMB = 0; sttMB = 0; llmMB = 0; vocalLoaded = false; vocalMB = 0; ttsLoaded = false; ttsMB = 0
    }

    func restart() { stop(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.start() } }

    private func launch() async {
        guard FileManager.default.isExecutableFile(atPath: Paths.python) else {
            await MainActor.run { self.status = .failed("Python venv not found at \(Paths.python)") }
            return
        }
        // Kill a stale server left over from a previous crash.
        if let h = try? await health(), let pid = h["pid"] as? Int32 ?? (h["pid"] as? Int).map(Int32.init) {
            kill(pid, SIGTERM)
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        try? FileManager.default.createDirectory(at: Paths.logDir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: Paths.serverLog.path) {
            FileManager.default.createFile(atPath: Paths.serverLog.path, contents: nil)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Paths.python)
        p.arguments = ["-I", "-u", Paths.serverScript, "--config", SettingsStore.file.path,
                       "--port", String(port), "--parent-pid", String(getpid())]
        p.currentDirectoryURL = URL(fileURLWithPath: Paths.root)
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"; env["TOKENIZERS_PARALLELISM"] = "false"
        p.environment = env
        if let fh = try? FileHandle(forWritingTo: Paths.serverLog) {
            fh.seekToEndOfFile(); p.standardOutput = fh; p.standardError = fh
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.wantRunning else { return }
                self.status = .failed("Server exited (\(proc.terminationStatus))")
                self.sttLoaded = false; self.llmLoaded = false
                let d = self.restartDelay; self.restartDelay = min(d * 2, 30)
                DispatchQueue.main.asyncAfter(deadline: .now() + d) { if self.wantRunning { self.start() } }
            }
        }
        do { try p.run(); process = p } catch {
            await MainActor.run { self.status = .failed(error.localizedDescription) }
        }
    }

    @MainActor func refreshStats() async { await pollHealth() }

    @MainActor private func pollHealth() async {
        guard wantRunning else { return }
        appMB = footprintMB(pid: getpid()) ?? 0
        if let h = try? await health() {
            status = .running; restartDelay = 1
            sttLoaded = h["stt_loaded"] as? Bool ?? false
            llmLoaded = h["llm_loaded"] as? Bool ?? false
            sttMB = h["stt_mb"] as? Int ?? 0
            llmMB = h["llm_mb"] as? Int ?? 0
            vocalLoaded = h["vocal_loaded"] as? Bool ?? false
            vocalMB = h["vocal_mb"] as? Int ?? 0
            ttsLoaded = h["tts_loaded"] as? Bool ?? false
            ttsMB = h["tts_mb"] as? Int ?? 0
            if let pid = (h["pid"] as? Int).map(Int32.init) { serverMB = footprintMB(pid: pid) ?? 0 }
        } else if case .running = status { status = .starting }
    }

    var isRunning: Bool { if case .running = status { return true } else { return false } }

    // MARK: HTTP
    private func request(_ path: String, method: String = "GET", body: Data? = nil,
                         type: String = "application/json", timeout: TimeInterval = 30) -> URLRequest {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: timeout)
        r.httpMethod = method
        r.setValue("1", forHTTPHeaderField: "X-SpeakAI")
        if let body { r.httpBody = body; r.setValue(type, forHTTPHeaderField: "Content-Type") }
        return r
    }

    func health() async throws -> [String: Any] {
        let (d, _) = try await URLSession.shared.data(for: request("/health", timeout: 1.5))
        return (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }

    /// Waits until the server answers (it may still be starting). Throws on timeout.
    func waitUntilReady(timeout: TimeInterval = 60) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if (try? await health()) != nil { await MainActor.run { self.status = .running }; return }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw NSError(domain: "SpeakAI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Voice engine not responding"])
    }

    func warmup(stt: Bool = true, llm: Bool) {
        let body = try? JSONSerialization.data(withJSONObject: ["stt": stt, "llm": llm])
        URLSession.shared.dataTask(with: request("/warmup", method: "POST", body: body)).resume()
    }

    /// Loads the cloned-voice engine in the background (≈ 30 s the first time), so reading starts sooner.
    func ttsWarmup(voice: String) {
        let body = try? JSONSerialization.data(withJSONObject: ["voice": voice])
        URLSession.shared.dataTask(with: request("/tts/warmup", method: "POST", body: body)).resume()
    }

    /// Streams synthesized audio: one array of mono Float32 samples per chunk (sentence group), as soon as it is ready.
    func ttsStream(text: String, lang: Lang, voice: String, rate: Double, natural: Bool) -> AsyncThrowingStream<(Double, [Float]), Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let body = try JSONSerialization.data(withJSONObject: ["text": text, "lang": lang.code, "voice": voice, "rate": rate, "natural": natural])
                    let (bytes, resp) = try await URLSession.shared.bytes(for: self.request("/tts", method: "POST", body: body, timeout: 900))
                    guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                        throw NSError(domain: "SpeakAI", code: 5, userInfo: [NSLocalizedDescriptionKey: "Voice engine refused the request"])
                    }
                    var buf = Data(); var need = 9; var header: (type: UInt8, rate: UInt32, n: Int)?
                    for try await b in bytes {
                        buf.append(b)
                        guard buf.count >= need else { continue }
                        if let h = header {
                            if h.type == 0 {
                                let samples = buf.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self).prefix(h.n)) }
                                cont.yield((Double(h.rate), samples))
                            } else {
                                throw NSError(domain: "SpeakAI", code: 6, userInfo: [NSLocalizedDescriptionKey: String(decoding: buf, as: UTF8.self)])
                            }
                            buf.removeAll(keepingCapacity: true); header = nil; need = 9
                        } else {
                            let t = buf[buf.startIndex]
                            let rate = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self) }
                            let n = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 5, as: UInt32.self) }
                            buf.removeAll(keepingCapacity: true)
                            if t == 1 { cont.finish(); return }
                            header = (t, rate, Int(n)); need = t == 0 ? Int(n) * 4 : Int(n)
                        }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// "Make it naturally vocal": the text rewritten for the ear by the local LLM, sentence by sentence as it is produced.
    func vocalize(_ text: String, lang: Lang) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    try await self.waitUntilReady(timeout: 15)
                    let body = try JSONSerialization.data(withJSONObject: ["text": text, "lang": lang.code])
                    let (bytes, resp) = try await URLSession.shared.bytes(for: self.request("/vocalize", method: "POST", body: body, timeout: 180))
                    guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                        throw NSError(domain: "SpeakAI", code: 7, userInfo: [NSLocalizedDescriptionKey: "Voice engine refused the request"])
                    }
                    for try await line in bytes.lines {
                        guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                        if let t = o["text"] as? String { cont.yield(t) }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    func unload() {
        URLSession.shared.dataTask(with: request("/unload", method: "POST", body: Data("{}".utf8))).resume()
    }

    func transcribe(_ samples: [Float], lang: Lang) async throws -> String {
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let (d, resp) = try await URLSession.shared.data(for: {
            var r = request("/transcribe?lang=\(lang.code)", method: "POST", body: data,
                            type: "application/octet-stream", timeout: 180)
            r.httpBody = data
            return r
        }())
        let obj = (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        if (resp as? HTTPURLResponse)?.statusCode != 200 {
            throw NSError(domain: "SpeakAI", code: 3, userInfo: [NSLocalizedDescriptionKey: obj["error"] as? String ?? "STT failed"])
        }
        return (obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func refine(_ text: String, lang: Lang) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["text": text, "lang": lang.code])
        let (d, resp) = try await URLSession.shared.data(for: request("/refine", method: "POST", body: body, timeout: 40))
        let obj = (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        if (resp as? HTTPURLResponse)?.statusCode != 200 {
            throw NSError(domain: "SpeakAI", code: 4, userInfo: [NSLocalizedDescriptionKey: obj["error"] as? String ?? "Refine failed"])
        }
        return (obj["text"] as? String ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
