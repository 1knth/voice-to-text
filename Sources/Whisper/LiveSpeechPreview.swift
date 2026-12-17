import AVFoundation
import Foundation
import Speech

final class LiveSpeechPreview {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation: UInt64 = 0

    static func requestAuthorizationIfNeeded() {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return }
        SFSpeechRecognizer.requestAuthorization { _ in }
    }

    func start(onUpdate: @escaping (String) -> Void) {
        stop()
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else { return }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = true

        lock.lock()
        generation &+= 1
        let activeGeneration = generation
        request = req
        lock.unlock()

        let recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, _ in
            guard let self, let result else { return }
            let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            DispatchQueue.main.async {
                self.lock.lock()
                let matches = self.generation == activeGeneration
                self.lock.unlock()
                if matches { onUpdate(text) }
            }
        }

        lock.lock()
        if generation == activeGeneration {
            task = recognitionTask
        } else {
            recognitionTask.cancel()
        }
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let activeRequest = request
        lock.unlock()
        activeRequest?.append(buffer)
    }

    func stop() {
        lock.lock()
        generation &+= 1
        let activeRequest = request
        let activeTask = task
        request = nil
        task = nil
        lock.unlock()
        activeRequest?.endAudio()
        activeTask?.cancel()
    }
}
