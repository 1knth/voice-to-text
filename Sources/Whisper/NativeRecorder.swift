import AVFoundation
import AudioToolbox
import Foundation
import WhisperCapture
import WhisperCore

struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// Preallocated bounded capture pool; conversion and disk writes happen on a worker.
final class NativeRecorder {
    private static let slotCount = 128
    private static let slotFrames: AVAudioFrameCount = 1024
    private struct ConnectedInput: Equatable {
        let device: AudioObjectID
        let sampleRate: Double
    }
    private var engine = AVAudioEngine()
    private var connectedInput: ConnectedInput?
    private let worker = DispatchQueue(label: "Whisper.audio-writer", qos: .userInitiated)
    private let lifecycle = SerialLifecycleQueue(label: "Whisper.audio-lifecycle")
    private var slots: [AVAudioPCMBuffer] = []
    private var ring: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var converter: AVAudioConverter?
    private var file: AVAudioFile?
    private var outputFormat: AVAudioFormat?
    private var reportedReady = false
    private var captureFault = false
    private var writerError: Error?
    private var configurationObserver: NSObjectProtocol?
    private var frameBudget = 0
    private var capturedFrames = 0
    private var reachedLimit = false
    var onReady: (() -> Void)?
    var onFailure: ((Error) -> Void)?
    var onLimit: (() -> Void)?
    var onConvertedBuffer: ((AVAudioPCMBuffer) -> Void)?

    deinit { if let ring { whisper_capture_destroy(ring) } }

    func connectAsync(inputUID: String) {
        lifecycle.submit { [weak self] in try? self?.connect(inputUID: inputUID) }
    }

    /// Serialize blocking engine setup away from the main thread. Stop requests use
    /// the same queue, so a release during setup cannot race engine startup.
    func startAsync(url: URL, durationLimit: TimeInterval, inputUID: String, completion: @escaping (Error?) -> Void) {
        lifecycle.submit { [weak self] in
            guard let self else { return }
            let result: Result<Void, Error>
            do { try self.start(url: url, durationLimit: durationLimit, inputUID: inputUID); result = .success(()) }
            catch { result = .failure(error) }
            DispatchQueue.main.async {
                if case .failure(let error) = result { completion(error) }
                else { completion(nil) }
            }
        }
    }

    func stopAsync(completion: @escaping (Error?) -> Void) {
        lifecycle.submit { [weak self] in
            let error = self?.stop()
            DispatchQueue.main.async { completion(error) }
        }
    }

    func start(url: URL, durationLimit: TimeInterval, inputUID: String) throws {
        try connect(inputUID: inputUID)
        try prepare(url: url, format: engine.inputNode.outputFormat(forBus: 0), durationLimit: durationLimit)
        do { try engine.start() } catch { _ = stop(); throw error }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                // Binding the input posts one change while the engine keeps running;
                // only a change that stopped the engine interrupts recording.
                guard let self, !self.engine.isRunning else { return }
                self.onFailure?(AppFailure("Microphone configuration changed. Recording stopped; try again with the intended input."))
            }
    }

    private func connect(inputUID: String) throws {
        guard let device = AudioInput.deviceID(uid: inputUID) else {
            throw AppFailure("No microphone selected. Choose one in Whisper Settings → Audio.")
        }
        let input = ConnectedInput(device: device, sampleRate: AudioInput.sampleRate(device))
        if connectedInput == input { return }
        engine = AVAudioEngine()
        connectedInput = nil
        let node = engine.inputNode
        try bindInput(node, to: device)
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AppFailure("Unsupported microphone format. Try the system default microphone.")
        }
        let sink = AVAudioSinkNode { [weak self] _, frames, buffers in
            self?.capture(buffers, frameCount: Int(frames))
            return noErr
        }
        engine.attach(sink)
        engine.connect(node, to: sink, format: format)
        engine.prepare()
        connectedInput = input
    }

    /// Left unbound, macOS AVAudioEngine runs input through an aggregate with the
    /// default output device. When that output cannot clock with the mic (for
    /// example HDMI display audio), start stalls for ~10 s and then fails.
    private func bindInput(_ node: AVAudioInputNode, to device: AudioObjectID) throws {
        var device = device
        guard let unit = node.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &device, UInt32(MemoryLayout<AudioObjectID>.size)) == noErr else {
            throw AppFailure("Could not open the selected microphone.")
        }
    }

    private func prepare(url: URL, format: AVAudioFormat, durationLimit: TimeInterval) throws {
        guard ring == nil else { throw AppFailure("Recorder already used.") }
        guard whisper_level_is_lock_free() != 0 else {
            throw AppFailure("Lock-free microphone level updates are unavailable on this system.")
        }
        guard format.sampleRate > 0, format.sampleRate <= 192000,
              format.channelCount > 0, format.channelCount <= 8,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: output) else {
            throw AppFailure("Unsupported microphone format. Try the system default microphone.")
        }
        self.converter = converter; outputFormat = output
        file = try AVAudioFile(forWriting: url, settings: output.settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        slots = try (0..<Self.slotCount).map { _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.slotFrames) else {
                throw AppFailure("Could not allocate capture buffers.")
            }
            return buffer
        }
        guard let ring = whisper_capture_create(UInt32(Self.slotCount)) else {
            throw AppFailure("Could not allocate a lock-free audio queue.")
        }
        self.ring = ring
        reportedReady = false; captureFault = false; writerError = nil
        frameBudget = Int(format.sampleRate * durationLimit)
        capturedFrames = 0; reachedLimit = false
        let timer = DispatchSource.makeTimerSource(queue: worker)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume(); self.timer = timer
    }

    private func capture(_ bufferList: UnsafePointer<AudioBufferList>, frameCount: Int) {
        guard !captureFault, !reachedLimit, let ring, frameCount > 0 else { return }
        let channels = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard channels.count == Int(slots[0].format.channelCount) else {
            captureFailure("Microphone audio format changed during recording."); return
        }
        let frames = min(frameCount, max(0, frameBudget - capturedFrames))
        var offset = 0
        while offset < frames {
            let index = whisper_capture_begin_write(ring)
            guard index >= 0 else {
                captureFailure("Audio writer fell behind: the capture queue is full."); return
            }
            let slot = slots[Int(index)]
            guard let dst = slot.floatChannelData else {
                captureFailure("Audio capture buffer unavailable."); return
            }
            let count = min(Int(slot.frameCapacity), frames - offset)
            slot.frameLength = AVAudioFrameCount(count)
            var peak: Float = 0
            for channel in 0..<channels.count {
                guard let samples = channels[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
                let source = samples.advanced(by: offset)
                memcpy(dst[channel], source, count * MemoryLayout<Float>.size)
                // Sample a bounded subset while copying; never scan the whole tap buffer twice.
                stride(from: 0, to: count, by: 16).forEach { peak = max(peak, abs(source[$0])) }
            }
            whisper_capture_commit_write(ring)
            // Single atomic overwrite: audio callbacks never enqueue UI work.
            // Boost only the HUD meter; captured samples and recording gain stay unchanged.
            whisper_level_store(min(1, peak * 8))
            capturedFrames += count; offset += count
        }
        if !reportedReady {
            reportedReady = true
            DispatchQueue.main.async { [weak self] in self?.onReady?() }
        }
        if capturedFrames >= frameBudget {
            reachedLimit = true
            DispatchQueue.main.async { [weak self] in self?.onLimit?() }
        }
    }

    private func captureFailure(_ message: String) {
        captureFault = true
        DispatchQueue.main.async { [weak self] in self?.onFailure?(AppFailure(message)) }
    }

    private func drain() {
        guard let ring else { return }
        while true {
            let index = whisper_capture_begin_read(ring)
            guard index >= 0 else { return }
            if writerError == nil {
                do { try convert(slots[Int(index)]) }
                catch {
                    writerError = error
                    DispatchQueue.main.async { [weak self] in self?.onFailure?(error) }
                }
            }
            whisper_capture_commit_read(ring)
        }
    }

    private func convert(_ input: AVAudioPCMBuffer) throws {
        guard let converter, let outputFormat, let file else { return }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16000 / input.format.sampleRate) + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw AppFailure("Audio conversion allocation failed.")
        }
        var supplied = false
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return input
            }
            if let error { throw error }
            if output.frameLength > 0 {
                try file.write(from: output)
                onConvertedBuffer?(output)
            }
            if status == .error { throw AppFailure("Microphone conversion failed.") }
            if status != .haveData { break }
        }
    }

    /// Synthetic regression test using the real capture/queue/converter/writer path,
    /// without opening an input node, recording a microphone, or invoking inference.
    static func verifyCapture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-capture-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        for (rate, channels, limit) in [(48000.0, AVAudioChannelCount(1), 60.0),
                                       (96000.0, AVAudioChannelCount(2), 60.0),
                                       (44100.0, AVAudioChannelCount(1), 60.0),
                                       (48000.0, AVAudioChannelCount(1), 0.5)] {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                            channels: channels, interleaved: false),
                  let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12000),
                  let data = input.floatChannelData else { throw AppFailure("Capture test setup failed.") }
            let url = root.appendingPathComponent("fixture.wav")
            let recorder = NativeRecorder()
            try recorder.prepare(url: url, format: format, durationLimit: limit)
            var sourceFrames = 0
            for block in 0..<120 {
                let count = [4800, 8192, 12000, 1024][block % 4]
                input.frameLength = AVAudioFrameCount(count)
                for channel in 0..<Int(channels) {
                    for frame in 0..<count {
                        data[channel][frame] = Float(0.15 * sin(2 * .pi * 440 * Double(sourceFrames + frame) / rate))
                    }
                }
                recorder.capture(input.audioBufferList, frameCount: count)
                sourceFrames += count
                // Keep synthetic production paced to the real writer; wall-clock
                // input is intentionally accelerated rather than a microphone test.
                recorder.worker.sync { recorder.drain() }
                if recorder.captureFault {
                    _ = recorder.stop(); throw AppFailure("Synthetic capture unexpectedly stopped.")
                }
            }
            if let error = recorder.stop() { throw error }
            let file = try AVAudioFile(forReading: url)
            let captured = min(sourceFrames, Int(rate * limit))
            let expected = Int64((Double(captured) * 16000 / rate).rounded())
            guard abs(file.length - expected) <= 1, file.processingFormat.channelCount == 1,
                  file.processingFormat.sampleRate == 16000 else {
                throw AppFailure("Capture test lost frames: expected \(expected), wrote \(file.length).")
            }
            guard let output = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
                throw AppFailure("Capture test output unavailable.")
            }
            try file.read(into: output, frameCount: AVAudioFrameCount(file.length))
            guard let samples = output.floatChannelData, output.frameLength > 0 else {
                throw AppFailure("Capture test output is empty.")
            }
            // Verify waveform continuity across hardware callback/slot boundaries,
            // allowing resampler start/end transients. Missing slices break this.
            var squareError = 0.0
            let start = 128, end = Int(output.frameLength) - 128
            for frame in start..<end {
                let expectedSample = 0.15 * sin(2 * .pi * 440 * Double(frame) / 16000)
                let delta = Double(samples[0][frame]) - expectedSample
                squareError += delta * delta
            }
            guard sqrt(squareError / Double(end - start)) < 0.02 else {
                throw AppFailure("Capture test waveform discontinuity.")
            }
            print("Capture passed: \(Int(rate)) Hz, \(channels) channel(s), \(String(format: "%.2f", Double(file.length) / 16000)) seconds, 4,800–12,000-frame callbacks.")
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Live check of the configured input through the real recorder; records two
    /// seconds into a private temporary file that is deleted afterwards.
    static func verifyMicrophone() throws {
        var config = Configuration()
        if let data = UserDefaults.standard.data(forKey: "configuration"),
           let saved = try? JSONDecoder().decode(Configuration.self, from: data) { config = saved }
        let name = AudioInput.all().first { $0.uid == config.inputDeviceUID }?.name ?? "System Default"
        print("Input: \(name) (\(config.inputDeviceUID.isEmpty ? "default" : config.inputDeviceUID))")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-mic-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("recording.wav")
        let recorder = NativeRecorder()
        var ready: Date?, failure: Error?
        recorder.onReady = { ready = Date() }
        recorder.onFailure = { failure = $0 }
        try recorder.connect(inputUID: config.inputDeviceUID)
        let began = Date()
        try recorder.start(url: url, durationLimit: 60, inputUID: config.inputDeviceUID)
        print(String(format: "Engine started in %.2f s.", Date().timeIntervalSince(began)))
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let stopError = recorder.stop()
        if let failure { throw failure }
        if let stopError { throw stopError }
        guard let ready else { throw AppFailure("No audio arrived within two seconds.") }
        print(String(format: "First audio after %.2f s; peak level %.3f.", ready.timeIntervalSince(began),
                     whisper_level_load()))
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw AppFailure("Microphone test output unavailable.")
        }
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData?[0], count: Int(buffer.frameLength))
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        print(String(format: "Wrote %.2f s of 16 kHz audio; recording peak %.4f.", Double(file.length) / 16000, peak))
        if peak == 0 { throw AppFailure("The microphone delivered pure silence. A MacBook mutes its built-in microphone while the lid is closed, and macOS also sends silence when microphone permission is missing.") }
    }

    /// Caller must stop capture before deleting audio. Worker completion closes the file.
    @discardableResult func stop() -> Error? {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.stop(); timer?.cancel(); timer = nil
        worker.sync {
            drain()
            if let converter, let format = outputFormat, let file, writerError == nil,
               let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) {
                var error: NSError?
                var status: AVAudioConverterOutputStatus = .haveData
                while status == .haveData {
                    status = converter.convert(to: output, error: &error) { _, state in
                        state.pointee = .endOfStream; return nil
                    }
                    if let error { writerError = error; break }
                    do { if output.frameLength > 0 { try file.write(from: output) } }
                    catch { writerError = error; break }
                }
            }
            file = nil; converter = nil
        }
        return writerError
    }
}
