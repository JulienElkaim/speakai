import AVFoundation

/// Captures the microphone as 16 kHz mono Float32 (what Whisper wants) and feeds a live level meter.
final class AudioRecorder {
    let meter = LevelMeter()
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private let lock = NSLock()
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private(set) var isRunning = false

    static var micStatus: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    static func requestMic() async -> Bool {
        switch micStatus {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// `keep: true` resumes after a pause, appending to what was already recorded.
    func start(keep: Bool = false) throws {
        guard !isRunning else { return }
        if !keep { lock.lock(); samples.removeAll(keepingCapacity: true); lock.unlock() }
        meter.reset()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "SpeakAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio input device"])
        }
        converter = conv
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    /// Stops capture and returns everything recorded.
    /// Releases the microphone but keeps the samples so far.
    func pause() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        meter.reset()
    }

    @discardableResult
    func stop() -> [Float] {
        if isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            isRunning = false
        }
        meter.reset()
        lock.lock(); defer { lock.unlock() }
        let out = samples
        samples.removeAll(keepingCapacity: false)
        return out
    }

    var duration: Double { lock.lock(); defer { lock.unlock() }; return Double(samples.count) / 16_000 }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard err == nil, let ch = out.floatChannelData?[0], out.frameLength > 0 else { return }
        let n = Int(out.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += ch[i] * ch[i] }
        meter.push(rms: (sum / Float(n)).squareRoot())
        lock.lock()
        samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: n))
        lock.unlock()
    }

    /// Trim leading/trailing silence (keeps a little padding) so Whisper doesn't hallucinate on dead air.
    static func trimSilence(_ s: [Float], threshold: Float = 0.006) -> [Float] {
        let win = 320 // 20 ms
        func loud(_ i: Int) -> Bool {
            let end = min(i + win, s.count)
            var sum: Float = 0
            for j in i..<end { sum += s[j] * s[j] }
            return (sum / Float(max(end - i, 1))).squareRoot() > threshold
        }
        var first = 0
        while first < s.count, !loud(first) { first += win }
        guard first < s.count else { return [] }
        var last = s.count - 1
        while last > first, !loud(max(last - win, 0)) { last -= win }
        let pad = 4_800 // 300 ms
        return Array(s[max(first - pad, 0)..<min(last + pad, s.count)])
    }

    static func rms(_ s: [Float]) -> Float {
        guard !s.isEmpty else { return 0 }
        var sum: Float = 0
        for v in s { sum += v * v }
        return (sum / Float(s.count)).squareRoot()
    }
}
