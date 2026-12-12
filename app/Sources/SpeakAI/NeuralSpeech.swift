import AVFoundation

/// Plays a cloned voice: audio is synthesized by the server sentence group by sentence group and played as it arrives.
/// The island's visualiser follows the real output level.
@MainActor
final class NeuralSpeech {
    private let meter: LevelMeter
    private let server: ServerManager
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var task: Task<Void, Never>?
    private var generation = 0                // invalidates callbacks from a previous reading
    private var pending = 0                   // buffers scheduled but not finished playing
    private var streamEnded = false
    private var started = false
    private var onDone: ((String?) -> Void)?
    private(set) var isPaused = false

    init(meter: LevelMeter, server: ServerManager) {
        self.meter = meter
        self.server = server
        engine.attach(player)
    }

    /// `started` fires when the first audio is about to play; `done(nil)` on natural end, `done(message)` on failure.
    func speak(_ text: String, lang: Lang, voice: String, rate: Double, natural: Bool = false,
               started: @escaping () -> Void, done: @escaping (String?) -> Void) {
        stop(silently: true)
        generation += 1
        let gen = generation
        onDone = done; pending = 0; streamEnded = false; self.started = false; isPaused = false
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.server.waitUntilReady()
                for try await (sampleRate, samples) in self.server.ttsStream(text: text, lang: lang, voice: voice, rate: rate, natural: natural) {
                    guard gen == self.generation else { return }
                    if !self.started { self.started = true; started() }
                    self.schedule(samples, sampleRate: sampleRate, gen: gen)
                }
                guard gen == self.generation else { return }
                self.streamEnded = true
                self.checkFinished(gen)
            } catch {
                guard gen == self.generation, !Task.isCancelled else { return }
                self.finish(error.localizedDescription, gen: gen)
            }
        }
    }

    private func prepareEngine(sampleRate: Double) {
        if format?.sampleRate != sampleRate {
            if engine.isRunning { engine.stop() }
            engine.mainMixerNode.removeTap(onBus: 0)
            engine.disconnectNodeOutput(player)
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [meter] buf, _ in
                guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
                var sum: Float = 0
                for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
                meter.push(rms: (sum / Float(buf.frameLength)).squareRoot())
            }
        }
        if !engine.isRunning { engine.prepare(); try? engine.start() }
    }

    private func schedule(_ samples: [Float], sampleRate: Double, gen: Int) {
        prepareEngine(sampleRate: sampleRate)
        guard let format, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count) }
        pending += 1
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                self.pending -= 1
                self.checkFinished(gen)
            }
        }
        if !isPaused, !player.isPlaying { player.play() }
    }

    private func checkFinished(_ gen: Int) {
        guard gen == generation, streamEnded, pending <= 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in    // let the tail ring out
            guard let self, gen == self.generation else { return }
            self.finish(nil, gen: gen)
        }
    }

    private func finish(_ message: String?, gen: Int) {
        guard gen == generation else { return }
        player.stop()
        meter.reset()
        let cb = onDone; onDone = nil
        cb?(message)
    }

    // Pausing before the first audio arrives counts too: `schedule` then holds it until resume.
    func pause() { if player.isPlaying { player.pause() }; isPaused = true }
    func resume() { if isPaused { isPaused = false; if pending > 0, engine.isRunning { player.play() } } }

    func stop(silently: Bool = false) {
        generation += 1                         // callbacks from the stopped reading are ignored
        task?.cancel(); task = nil
        player.stop()
        isPaused = false; pending = 0
        meter.reset()
        if silently { onDone = nil } else { let cb = onDone; onDone = nil; cb?(nil) }
    }
}
