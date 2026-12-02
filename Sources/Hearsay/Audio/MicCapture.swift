import AVFoundation
import CoreAudio
import HearsayCore

/// Mic through AVAudioEngine with voice processing OFF (it stops Zoom and Meet hearing the user and
/// turns call audio down; echo is removed from the transcript instead). Rebuilds itself on device
/// changes once the input device settles (`OutputSettle`); `RestartGeneration` makes an older rebuild
/// chain stop when a newer one or `stop()` begins. Main-thread API; buffers arrive on the engine's tap thread.
final class MicCapture {
    private let log = HSLog("mic")
    private let url: URL
    private let meetingStart: UInt64
    private let generation = RestartGeneration()
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var removeInputListener: (() -> Void)?
    private var removeDeviceListeners: (() -> Void)?
    private var watchedInput = AudioObjectID(kAudioObjectUnknown)
    private var lastInputChange: Double?
    private(set) var writer: CAFStreamWriter?
    private(set) var isMuted = false
    private var stopped = false
    /// Called on the tap thread with (dBFS, host seconds).
    var onBuffer: (@Sendable (Float, Double) -> Void)?
    /// Every buffer and its host time, on the audio thread (the live transcript).
    var onPCM: (@Sendable (AVAudioPCMBuffer, UInt64) -> Void)?
    /// Set by the session; while paused every buffer is dropped.
    var gate: PauseGate?

    init(url: URL, meetingStartHostTime: UInt64) {
        self.url = url
        self.meetingStart = meetingStartHostTime
    }

    func start(muted: Bool = false) throws {
        stopped = false
        isMuted = muted
        if let input = try? CA.defaultInputDevice() { watch(input) }
        if !muted { try build() }
        removeInputListener = CA.listen(CA.system, kAudioHardwarePropertyDefaultInputDevice) { [weak self] in
            guard let self else { return }
            self.inputChanged()
            if let input = try? CA.defaultInputDevice() { self.watch(input) }
            if !self.isMuted { self.restart(reason: "default input device changed") }
        }
    }

    func setMuted(_ muted: Bool) {
        guard !stopped, muted != isMuted else { return }
        isMuted = muted
        let token = generation.begin()
        if muted {
            log.info("Mic muted")
            teardown()
        } else {
            log.info("Mic unmuted")
            retry(token, attempt: 1)
        }
    }

    /// Tears the engine down and rebuilds it once the input device has settled.
    func restart(reason: String) {
        guard !stopped, !isMuted else { return }
        let token = generation.begin()
        log.info("Rebuilding mic engine: \(reason)")
        teardown()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.retry(token, attempt: 1) }
    }

    private func retry(_ token: RestartGeneration.Token, attempt: Int, waitingSince: Double? = nil) {
        guard generation.isCurrent(token), !stopped, !isMuted else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let since = waitingSince ?? now
        let wait = OutputSettle.wait(now: now, lastChange: lastInputChange, waitingSince: since, quiet: 1.5, maxWait: 10)
        if wait > 0 {
            if waitingSince == nil { log.info("Waiting for the input device to settle before rebuilding mic") }
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.retry(token, attempt: attempt, waitingSince: since)
            }
            return
        }
        do {
            try build()
            log.info("Mic engine rebuilt (attempt \(attempt))")
        } catch {
            log.error("Mic rebuild attempt \(attempt) failed: \(error)")
            teardown()
            let delay = min(5.0, Double(attempt))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.retry(token, attempt: attempt + 1) }
        }
    }

    func stop() -> AudioStream? {
        stopped = true
        generation.cancel()
        removeInputListener?()
        removeInputListener = nil
        removeDeviceListeners?()
        removeDeviceListeners = nil
        watchedInput = AudioObjectID(kAudioObjectUnknown)
        teardown()
        return writer?.finish()
    }

    private func inputChanged() { lastInputChange = ProcessInfo.processInfo.systemUptime }

    private func watch(_ input: AudioObjectID) {
        guard input != kAudioObjectUnknown, input != watchedInput else { return }
        removeDeviceListeners?()
        watchedInput = input
        let rate = CA.listen(input, kAudioDevicePropertyNominalSampleRate) { [weak self] in self?.inputChanged() }
        let streams = CA.listen(input, kAudioDevicePropertyStreams) { [weak self] in self?.inputChanged() }
        removeDeviceListeners = { rate(); streams() }
    }

    private func build() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        try tryObjC("disable voice processing") {
            if input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(false) }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw ObjCException(description: "mic input has no format (no input device, or microphone access denied)")
        }
        if writer == nil {
            writer = try CAFStreamWriter(kind: .mic, url: url, sampleRate: format.sampleRate,
                                         channels: Int(format.channelCount), meetingStartHostTime: meetingStart)
            log.info("Mic format \(format.sampleRate) Hz x \(format.channelCount)")
        }
        let writer = self.writer!
        let onBuffer = self.onBuffer
        let onPCM = self.onPCM
        let gate = self.gate
        let channelLog = ChannelLog(channels: Int(format.channelCount), frames: Int(format.sampleRate * 2), log: log)
        try tryObjC("install mic tap") {
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
                let raw = when.isHostTimeValid ? when.hostTime : HostClock.now()
                if gate?.drops(raw) == true { return }
                let host = gate?.shift(raw) ?? raw  // recording clock: pauses cut out
                channelLog.observe(buffer)
                let db = writer.append(buffer, hostTime: host)
                onBuffer?(db, HostClock.seconds(raw))
                onPCM?(buffer, host)
            }
        }
        engine.prepare()
        try tryObjC("start engine") { try engine.start() }
        self.engine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.restart(reason: "audio configuration changed") }
    }

    private func teardown() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        guard let engine else { return }
        try? tryObjC("stop engine") {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        self.engine = nil
    }
}

/// Logs each input channel's level over the first two seconds of a tap, once, so a device whose mic
/// sits on one of several inputs (a 4-input MOTU) is visible in the log without opening the file.
final class ChannelLog: @unchecked Sendable {
    private let channels: Int
    private let target: Int
    private let log: HSLog
    private var power: [Float]
    private var seen = 0
    private var done = false

    init(channels: Int, frames: Int, log: HSLog) {
        self.channels = channels; self.target = frames; self.log = log
        power = Array(repeating: 0, count: channels)
    }

    /// Audio thread. Accumulates mean square per channel until `target` frames, then logs.
    func observe(_ buffer: AVAudioPCMBuffer) {
        guard !done, let data = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        for c in 0..<min(channels, Int(buffer.format.channelCount)) {
            var sum: Float = 0
            let ch = data[c]
            for i in 0..<n { sum += ch[i] * ch[i] }
            power[c] += sum
        }
        seen += n
        guard seen >= target else { return }
        done = true
        let levels = power.map { $0 > 0 ? max(-120, 10 * log10($0 / Float(seen))) : -120 }
        let floorPower = powf(10, ChannelFold.activeFloorDBFS / 10) * Float(seen)
        let active = power.enumerated().filter { $0.element > floorPower }.map(\.offset)
        let text = levels.enumerated().map { String(format: "ch%d %.0f", $0.offset, $0.element) }.joined(separator: ", ")
        let secs = String(format: "%.1f", Double(seen) / buffer.format.sampleRate)
        log.info("Mic channels over \(secs) s: \(text) dBFS; active \(active)")
    }
}
