import AVFoundation
import Foundation
import WhisperCapture
import WhisperCore

final class ParakeetEngine {
    static let shared = ParakeetEngine()

    private let queue = DispatchQueue(label: "local.whisper.parakeet", qos: .userInitiated)
    private var handle: OpaquePointer?
    private var loadedModelPath: String?
    private var loadedCLIPath: String?
    private var idleUnload: DispatchWorkItem?
    private static let idleInterval: TimeInterval = 300

    func warmUp(config: Configuration) {
        guard InferenceCLI.isParakeet(config.cliPath) else { return }
        queue.async { [self] in
            _ = try? ensureLoaded(config: config)
            scheduleIdleUnload()
        }
    }

    func canHandle(config: Configuration) -> Bool {
        guard InferenceCLI.isParakeet(config.cliPath),
              let manifest = Bundle.main.url(forResource: "ApprovedInference", withExtension: "json"),
              let approval = try? InferenceApproval.load(from: manifest),
              approval.approvedForLocalTesting else { return false }
        return resolveLibraries(from: approval) != nil
    }

    func transcribeSamples(_ samples: [Float], config: Configuration,
                           completion: @escaping (Result<String?, Error>) -> Void) {
        queue.async { [self] in
            let result = Result<String?, Error> {
                try runSamples(samples, config: config)
            }
            scheduleIdleUnload()
            DispatchQueue.main.async { completion(result) }
        }
    }

    func transcribeAudioFile(_ url: URL, config: Configuration,
                             completion: @escaping (Result<String?, Error>) -> Void) {
        queue.async { [self] in
            let result = Result<String?, Error> {
                let file = try AVAudioFile(forReading: url)
                guard InferenceAudioPolicy.accepts(sampleRate: file.processingFormat.sampleRate,
                                                   channels: file.processingFormat.channelCount,
                                                   frames: file.length) else {
                    throw AppFailure("Speak for at least half a second. Audio must be mono 16 kHz and no longer than 60 seconds.")
                }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(file.length)) else {
                    throw AppFailure("Could not read captured audio.")
                }
                try file.read(into: buffer)
                guard let ptr = buffer.floatChannelData?[0] else {
                    throw AppFailure("Captured audio buffer unavailable.")
                }
                let samples = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
                return try runSamples(samples, config: config)
            }
            scheduleIdleUnload()
            DispatchQueue.main.async { completion(result) }
        }
    }

    func unload() {
        queue.async { [self] in
            idleUnload?.cancel()
            idleUnload = nil
            closeHandle()
        }
    }

    func unloadSync() {
        queue.sync {
            idleUnload?.cancel()
            idleUnload = nil
            closeHandle()
        }
    }

    private func runSamples(_ samples: [Float], config: Configuration) throws -> String? {
        guard !samples.isEmpty else { return nil }
        let handle = try ensureLoaded(config: config)
        var buffer = [CChar](repeating: 0, count: 65_536)
        let written = samples.withUnsafeBufferPointer { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return -1 }
            return whisper_parakeet_transcribe(handle, base, Int32(ptr.count), 4, &buffer, buffer.count)
        }
        guard written >= 0 else {
            throw AppFailure("Parakeet transcription failed.")
        }
        return Transcript.normalize(String(cString: buffer))
    }

    private func ensureLoaded(config: Configuration) throws -> OpaquePointer {
        if let handle, loadedCLIPath == config.cliPath, loadedModelPath == config.modelPath {
            return handle
        }
        closeHandle()

        guard let manifest = Bundle.main.url(forResource: "ApprovedInference", withExtension: "json") else {
            throw AppFailure("Local inference approval is missing. Use the built Whisper.app bundle.")
        }
        let approval = try InferenceApproval.load(from: manifest)
        try approval.validate(cli: config.cliPath, model: config.modelPath,
                              workingDirectory: Bundle.main.resourceURL ?? FileManager.default.temporaryDirectory)
        guard let libs = resolveLibraries(from: approval) else {
            throw AppFailure("Approved Parakeet libraries are missing from the manifest.")
        }

        guard let opened = whisper_parakeet_open(libs.ggml, libs.ggmlBase, libs.backendDir,
                                                 libs.parakeet, config.modelPath) else {
            throw AppFailure("Could not initialize the local Parakeet Metal engine.")
        }
        handle = opened
        loadedCLIPath = config.cliPath
        loadedModelPath = config.modelPath
        return opened
    }

    private func resolveLibraries(from approval: InferenceApproval)
        -> (ggml: String, ggmlBase: String, parakeet: String, backendDir: String)? {
        let paths = approval.artifacts.map(\.path)
        guard let parakeet = paths.first(where: { URL(fileURLWithPath: $0).lastPathComponent.hasPrefix("libparakeet.") }),
              let ggmlBase = paths.first(where: { URL(fileURLWithPath: $0).lastPathComponent.hasPrefix("libggml-base.") }),
              let ggml = paths.first(where: {
                  let name = URL(fileURLWithPath: $0).lastPathComponent
                  return name.hasPrefix("libggml.") && !name.hasPrefix("libggml-base.")
              }),
              let backendDir = approval.backendSearchDirectories.first(where: { dir in
                  FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("libggml-metal.so"))
              }) else { return nil }
        return (ggml, ggmlBase, parakeet, backendDir)
    }

    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.closeHandle()
        }
        idleUnload = work
        queue.asyncAfter(deadline: .now() + Self.idleInterval, execute: work)
    }

    private func closeHandle() {
        if let handle {
            whisper_parakeet_close(handle)
        }
        handle = nil
        loadedCLIPath = nil
        loadedModelPath = nil
    }
}
