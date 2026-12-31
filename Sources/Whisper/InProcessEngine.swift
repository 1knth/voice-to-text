import AVFoundation
import Foundation
import WhisperCapture
import WhisperCore

extension InferenceApproval {
    static func bundled(for engine: InferenceEngine) throws -> InferenceApproval {
        guard let manifest = Bundle.main.url(forResource: engine.manifestName, withExtension: "json") else {
            throw AppFailure("Local inference approval is missing. Use the built Whisper.app bundle.")
        }
        return try load(from: manifest)
    }
}

extension InferenceEngine {
    static var approved: [InferenceEngine] {
        allCases.filter { (try? InferenceApproval.bundled(for: $0))?.approvedForLocalTesting == true }
    }
}

extension Configuration {
    mutating func select(_ engine: InferenceEngine) {
        self.engine = engine
        guard let approval = try? InferenceApproval.bundled(for: engine), approval.approvedForLocalTesting else { return }
        cliPath = approval.cliPath
        modelPath = approval.modelPath
    }
}

private enum LoadedModel {
    case parakeet(OpaquePointer)
    case cohere(OpaquePointer)

    func transcribe(_ samples: [Float], isLiveCaption: Bool) -> String? {
        switch self {
        case .parakeet(let handle):
            var buffer = [CChar](repeating: 0, count: 65_536)
            let written = whisper_parakeet_transcribe(handle, samples, Int32(samples.count), 4, isLiveCaption,
                                                      &buffer, buffer.count)
            return written >= 0 ? String(cString: buffer) : nil
        case .cohere(let handle):
            return whisper_cohere_transcribe(handle, samples, Int32(samples.count), isLiveCaption).map { String(cString: $0) }
        }
    }

    func close() {
        switch self {
        case .parakeet(let handle): whisper_parakeet_close(handle)
        case .cohere(let handle): whisper_cohere_close(handle)
        }
    }
}

final class InProcessEngine {
    static let shared = InProcessEngine()

    private let queue = DispatchQueue(label: "local.whisper.inference", qos: .userInitiated)
    private var model: LoadedModel?
    private var loadedModelPath: String?
    private var loadedCLIPath: String?
    private var idleUnload: DispatchWorkItem?
    private static let idleInterval: TimeInterval = 300

    func warmUp(config: Configuration) {
        guard canHandle(config: config) else { return }
        queue.async { [self] in
            _ = try? ensureLoaded(config: config)
            scheduleIdleUnload()
        }
    }

    func canHandle(config: Configuration) -> Bool {
        guard let approval = try? InferenceApproval.bundled(for: config.engine),
              approval.approvedForLocalTesting else { return false }
        switch config.engine {
        case .cohereNano: return true
        case .standard: return InferenceCLI.isParakeet(config.cliPath) && resolveLibraries(from: approval) != nil
        }
    }

    func transcribeLiveCaption(_ samples: [Float], config: Configuration,
                               completion: @escaping (Result<String?, Error>) -> Void) {
        queue.async { [self] in
            let result = Result<String?, Error> {
                try runSamples(samples, config: config, isLiveCaption: true)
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
                return try runSamples(samples, config: config, isLiveCaption: false)
            }
            scheduleIdleUnload()
            DispatchQueue.main.async { completion(result) }
        }
    }

    func unload() {
        queue.async { [self] in
            idleUnload?.cancel()
            idleUnload = nil
            closeModel()
        }
    }

    func unloadSync() {
        queue.sync {
            idleUnload?.cancel()
            idleUnload = nil
            closeModel()
        }
    }

    private func runSamples(_ samples: [Float], config: Configuration, isLiveCaption: Bool) throws -> String? {
        let isMuted = samples.allSatisfy { $0 == 0 }
        guard !isMuted else { return nil }
        guard let text = try ensureLoaded(config: config).transcribe(samples, isLiveCaption: isLiveCaption) else {
            throw AppFailure("Local transcription failed.")
        }
        return Transcript.normalize(text)
    }

    private func ensureLoaded(config: Configuration) throws -> LoadedModel {
        if let model, loadedCLIPath == config.cliPath, loadedModelPath == config.modelPath {
            return model
        }
        closeModel()

        let approval = try InferenceApproval.bundled(for: config.engine)
        try approval.validate(cli: config.cliPath, model: config.modelPath,
                              workingDirectory: Bundle.main.resourceURL ?? FileManager.default.temporaryDirectory)
        let opened = try open(config: config, approval: approval)
        model = opened
        loadedCLIPath = config.cliPath
        loadedModelPath = config.modelPath
        return opened
    }

    private func open(config: Configuration, approval: InferenceApproval) throws -> LoadedModel {
        switch config.engine {
        case .cohereNano:
            guard let handle = whisper_cohere_open(config.cliPath, config.modelPath) else {
                throw AppFailure("Could not initialize the local Cohere engine.")
            }
            return .cohere(handle)
        case .standard:
            guard let libs = resolveLibraries(from: approval) else {
                throw AppFailure("Approved Parakeet libraries are missing from the manifest.")
            }
            guard let handle = whisper_parakeet_open(libs.ggml, libs.ggmlBase, libs.backendDir,
                                                     libs.parakeet, config.modelPath) else {
                throw AppFailure("Could not initialize the local Parakeet Metal engine.")
            }
            return .parakeet(handle)
        }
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
            self?.closeModel()
        }
        idleUnload = work
        queue.asyncAfter(deadline: .now() + Self.idleInterval, execute: work)
    }

    private func closeModel() {
        model?.close()
        model = nil
        loadedCLIPath = nil
        loadedModelPath = nil
    }
}
