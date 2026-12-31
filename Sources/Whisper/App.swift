import AppKit
import AVFoundation
import ApplicationServices
import Darwin
import WhisperCapture
import WhisperCore

private enum StartupDiagnostics {
    static let enabled = ProcessInfo.processInfo.environment["WHISPER_STARTUP_DIAGNOSTICS"] == "1"
    static let processEntry = DispatchTime.now().uptimeNanoseconds

    static func log(_ message: String) {
        guard enabled else { return }
        let line = "Whisper timing: \(message)\\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    static func launchReady() {
        let elapsed = milliseconds(since: processEntry)
        log(String(format: "process-entry-to-launch-ready %.1f ms", elapsed))
    }

    static func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}

private struct StartupMeasurement {
    private let began = DispatchTime.now().uptimeNanoseconds
    private var previous = DispatchTime.now().uptimeNanoseconds

    mutating func mark(_ stage: String) {
        guard StartupDiagnostics.enabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let delta = Double(now - previous) / 1_000_000
        let total = Double(now - began) / 1_000_000
        StartupDiagnostics.log(String(format: "keybind %@ +%.1f ms, %.1f ms since delivery", stage, delta, total))
        previous = now
    }
}

private final class LiveSampleBuffer {
    private let lock = NSLock()
    private var samples: [Float] = []
    private let limit = 60 * 16_000

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let ptr = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        lock.lock()
        let room = max(0, limit - samples.count)
        if room > 0 {
            let take = min(room, count)
            samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: take))
        }
        lock.unlock()
    }

    func snapshot(minTotal: Int, minDeltaFrom previousCount: Int) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        guard samples.count >= minTotal, samples.count - previousCount >= 3_200 else { return nil }
        return samples
    }

    func clear() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: "Ready", action: nil, keyEquivalent: "")
    private let resultLine = NSMenuItem(title: "Hold your shortcut to dictate", action: nil, keyEquivalent: "")
    private var cancelItem: NSMenuItem!, copyItem: NSMenuItem!
    private var themeItems: [HUDTheme: NSMenuItem] = [:]
    private let hotkey = HotkeyController()
    private let hud = RecordingHUD()
    private let liveSamples = LiveSampleBuffer()
    private var liveTimer: Timer?
    private var livePartialInFlight = false
    private var lastPartialSampleCount = 0
    private let settings = SettingsController()
    private let delivery = TargetDelivery()
    private var config = Configuration()
    private var jobConfig = Configuration()
    private var gate = JobGate()
    private var recorder: NativeRecorder?
    private var nextRecorder: NativeRecorder?
    private var recorderStopping = false
    private var transcriber: Transcriber?
    private var directory: URL?
    private var jobFiles: JobFiles?
    private var target: TargetSnapshot?
    private var maxTimer: Timer?, startupTimer: Timer?
    private var lastTranscript: String?
    private var observers: [NSObjectProtocol] = []
    private var quitting = false
    private var cancelling = false
    private var lockFD: Int32 = -1
    private var shortcutRecording = false
    private var shortcutRetryTimer: Timer?
    private var startupMeasurement: StartupMeasurement?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true).appendingPathComponent("Whisper", isDirectory: true)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            lockFD = open(support.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR, 0o600)
            guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { NSApp.terminate(nil); return }
            let temporaryRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("Whisper-TemporaryJobs", isDirectory: true)
            jobFiles = try JobFiles(root: temporaryRoot)
            try jobFiles?.removeRecognizedJobs()
            // Migrate away from durable Application Support audio storage. The
            // instance lock is already held; only marked jobs owned by us qualify.
            let legacyRoot = support.appendingPathComponent("TemporaryJobs", isDirectory: true)
            if FileManager.default.fileExists(atPath: legacyRoot.path) {
                try JobFiles(root: legacyRoot).removeRecognizedJobs()
            }
        } catch { NSApp.terminate(nil); return }
        if let data = UserDefaults.standard.data(forKey: "configuration"),
           let saved = try? JSONDecoder().decode(Configuration.self, from: data) { config = saved }
        config.validate()
        config.select(InferenceEngine.approved.contains(config.engine) ? config.engine : .standard)
        if UserDefaults.standard.integer(forKey: "shortcutDefaultsVersion") < 1 {
            if config.keyCode == 49 && config.modifiers == 0xC0000 {
                config.keyCode = Shortcut.defaultKey; config.modifiers = Shortcut.defaultModifiers
            }
            UserDefaults.standard.set(1, forKey: "shortcutDefaultsVersion")
            UserDefaults.standard.removeObject(forKey: "shortcutLabel")
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(config), forKey: "configuration")
        TargetSnapshot.prepareAccessibility()
        hud.setTheme(config.hudTheme)
        InProcessEngine.shared.warmUp(config: config)
        prepareNextRecorder()
        buildMenu(); bindShortcut()
        hotkey.onPress = { [weak self] action in self?.start(action: action) }
        hotkey.onRelease = { [weak self] in self?.stop() }
        hotkey.onCancel = { [weak self] in self?.cancel() }
        settings.onSave = { [weak self] config in
            guard let self else { return "App unavailable." }
            guard self.gate.phase == .idle else { return "Finish or cancel dictation before changing settings." }
            let shortcutChanged = self.config.keyCode != config.keyCode || self.config.modifiers != config.modifiers
            let themeChanged = self.config.hudTheme != config.hudTheme
            let engineChanged = self.config.engine != config.engine
            self.config = config
            UserDefaults.standard.set(try? JSONEncoder().encode(config), forKey: "configuration")
            if shortcutChanged { self.bindShortcut() }
            if engineChanged { InProcessEngine.shared.warmUp(config: config) }
            if themeChanged {
                self.hud.setTheme(config.hudTheme)
                self.updateThemeMenu()
            }
            return nil
        }
        settings.onPermission = { [weak self] in self?.permissionHelp() }
        settings.onEnableShortcut = { [weak self] in self?.enableShortcut() }
        settings.onShortcutRecording = { [weak self] recording in
            guard let self else { return }
            self.shortcutRecording = recording
            if recording { self.hotkey.uninstall() }
            else if !self.quitting { self.bindShortcut() }
        }
        shortcutRetryTimer = commonTimer(interval: 2, repeats: true) { [weak self] _ in
            guard let self, !self.quitting, !self.shortcutRecording else { return }
            if !AXIsProcessTrusted() {
                if self.gate.id != nil { self.cancel(message: "Shortcut permission was removed.") }
                self.hotkey.uninstall()
            } else if self.gate.phase == .idle && !self.hotkey.isInstalled {
                self.bindShortcut()
            }
            self.settings.setShortcutStatus(ready: self.hotkey.isInstalled)
            if self.gate.phase == .idle { self.updateIdleStatus() }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.hud.hide(immediately: true)
                self?.cancel()
                InProcessEngine.shared.unload()
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.prepareNextRecorder()
        })
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { _ in
                TargetSnapshot.prepareAccessibility()
            })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.hud.position() })
        if !AXIsProcessTrusted() { feedback("Enable the dictation shortcut in Settings.") }
        StartupDiagnostics.launchReady()
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Whisper")
        let menu = NSMenu(); menu.addItem(statusLine); menu.addItem(resultLine); menu.addItem(.separator())
        cancelItem = menu.addItem(withTitle: "Cancel Dictation", action: #selector(cancelAction), keyEquivalent: "")
        copyItem = menu.addItem(withTitle: "Copy Last Transcript", action: #selector(copyLast), keyEquivalent: "")
        let themeMenuItem = NSMenuItem(title: "HUD Theme", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        themeItems.removeAll()
        for theme in HUDTheme.allCases {
            let item = NSMenuItem(title: theme.label, action: #selector(selectTheme(_:)), keyEquivalent: "")
            item.representedObject = theme.rawValue
            item.target = self
            themeMenu.addItem(item)
            themeItems[theme] = item
        }
        themeMenuItem.submenu = themeMenu
        menu.addItem(themeMenuItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "Permission Help…", action: #selector(permissionHelp), keyEquivalent: "")
        menu.addItem(withTitle: "Enable Shortcut…", action: #selector(enableShortcut), keyEquivalent: "")
        menu.addItem(withTitle: "Recheck Shortcut", action: #selector(recheck), keyEquivalent: "")
        menu.addItem(.separator()); menu.addItem(withTitle: "Quit Whisper", action: #selector(quit), keyEquivalent: "q")
        menu.autoenablesItems = false
        for item in menu.items where item.action != nil { item.target = self }
        statusItem.menu = menu; updateThemeMenu(); refresh()
    }

    private func updateThemeMenu() {
        for (theme, item) in themeItems {
            item.state = theme == config.hudTheme ? .on : .off
        }
    }

    @objc private func selectTheme(_ sender: NSMenuItem) {
        guard gate.phase == .idle,
              let raw = sender.representedObject as? String,
              let theme = HUDTheme(rawValue: raw) else { return }
        config.hudTheme = theme
        UserDefaults.standard.set(try? JSONEncoder().encode(config), forKey: "configuration")
        hud.setTheme(theme)
        updateThemeMenu()
    }

    private func bindShortcut() {
        hotkey.keyCode = config.keyCode; hotkey.modifiers = CGEventFlags(rawValue: config.modifiers)
        if !hotkey.install() { feedback("Shortcut unavailable. Choose Enable Shortcut…") }
        settings.setShortcutStatus(ready: hotkey.isInstalled)
        if gate.phase == .idle { updateIdleStatus() }
    }
    private func updateIdleStatus() {
        if hotkey.secureInputEnabled {
            statusLine.title = "Shortcut paused by secure keyboard input"
        } else {
            statusLine.title = hotkey.isInstalled ? "Ready — hold \(Shortcut.display(key: config.keyCode, modifiers: config.modifiers))" : "Shortcut not enabled"
        }
        statusItem?.button?.toolTip = "Whisper — \(statusLine.title)"
    }
    private func refresh() {
        settings.setBusy(gate.phase != .idle)
        settings.setShortcutStatus(ready: hotkey.isInstalled)
        statusLine.title = gate.phase.label
        statusItem.button?.toolTip = "Whisper — \(gate.phase.label)"
        statusItem.button?.image = NSImage(systemSymbolName: gate.phase == .recording ? "mic.fill" : "mic",
            accessibilityDescription: gate.phase.label)
        cancelItem?.isEnabled = gate.phase != .idle; copyItem?.isEnabled = lastTranscript != nil
        for item in themeItems.values { item.isEnabled = gate.phase == .idle }
        hud.show(gate.phase, enabled: jobConfig.showHUD, theme: jobConfig.hudTheme)
        if gate.phase == .idle { updateIdleStatus() }
    }
    private func feedback(_ text: String) { resultLine.title = text; resultLine.toolTip = text }
    private func commonTimer(interval: TimeInterval, repeats: Bool, block: @escaping (Timer) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats, block: block)
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func start(action: DictationAction) {
        guard !quitting, NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let job = gate.begin() else { return }
        startupMeasurement = StartupMeasurement()
        startupMeasurement?.mark("hotkey-delivered")
        cancelling = false; jobConfig = config
        let targetApplication = NSWorkspace.shared.frontmostApplication
        hud.begin(on: nil, theme: jobConfig.hudTheme); refresh()
        startupMeasurement?.mark("hud-requested")
        // Accessibility queries can take hundreds of milliseconds. Keep them off
        // AppKit's run loop so the opening HUD animation can be presented promptly.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snapshot = TargetSnapshot.capture(frontmostApplication: targetApplication)
            DispatchQueue.main.async {
                guard let self, self.gate.owns(job),
                      [.starting, .recording, .stopping].contains(self.gate.phase) else { return }
                self.target = snapshot
                self.hud.begin(on: snapshot?.screen, theme: self.jobConfig.hudTheme)
            }
        }
        let permission = AVCaptureDevice.authorizationStatus(for: .audio)
        if permission == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.gate.owns(job) else { return }
                    // Permission prompts disturb the destination; require a fresh shortcut press.
                    self.finish(message: granted ? "Microphone allowed. Focus your input and try again." : "Microphone denied. Open Permission Help.")
                }
            }
            return
        }
        guard permission == .authorized else { finish(message: "Microphone access denied. Open Permission Help."); return }
        // Return to AppKit's run loop before allocating the capture pool and opening
        // the audio engine. This lets the starting HUD paint before setup work.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.gate.owns(job), self.gate.phase == .starting else { return }
            self.startRecorder(for: job)
        }
    }

    private func startRecorder(for job: UUID) {
        guard gate.owns(job), gate.phase == .starting else { return }
        do {
            guard let jobFiles else { throw AppFailure("Private temporary storage unavailable.") }
            let dir = try jobFiles.create()
            directory = dir
            let recorder = nextRecorder ?? NativeRecorder()
            nextRecorder = nil; self.recorder = recorder
            recorder.onReady = { [weak self] in
                guard let self, self.gate.advance(job, to: .recording) else { return }
                self.startupMeasurement?.mark("first-audio-callback")
                self.startupTimer?.invalidate(); self.startupTimer = nil; self.refresh()
            }
            recorder.onFailure = { [weak self] error in
                guard let self, self.gate.owns(job), !self.cancelling else { return }
                self.cancel(message: error.localizedDescription)
            }
            recorder.onLimit = { [weak self] in
                guard let self, self.gate.owns(job) else { return }
                self.stop()
            }
            InProcessEngine.shared.warmUp(config: jobConfig)
            if jobConfig.showHUD && jobConfig.hudTheme.showsLiveWords && InProcessEngine.shared.canHandle(config: jobConfig) {
                stopLiveStream()
                whisper_live_captions_set_active(true)
                recorder.onConvertedBuffer = { [weak self] buffer in
                    self?.liveSamples.append(buffer)
                }
                liveTimer = commonTimer(interval: 0.30, repeats: true) { [weak self] _ in
                    self?.pollLiveTranscript(job: job)
                }
            }
            startupMeasurement?.mark("recorder-setup-begin")
            recorder.startAsync(url: dir.appendingPathComponent("recording.wav"), durationLimit: jobConfig.recordingLimit,
                                inputUID: jobConfig.inputDeviceUID) { [weak self] error in
                guard let self, self.gate.owns(job) else { return }
                if let error { self.cancel(message: error.localizedDescription); return }
                guard self.gate.phase == .starting else { return }
                self.startupMeasurement?.mark("engine-start-returned")
            }
            maxTimer = commonTimer(interval: jobConfig.recordingLimit, repeats: false) { [weak self] _ in self?.stop() }
            startupTimer = commonTimer(interval: 5, repeats: false) { [weak self] _ in
                guard let self, self.gate.owns(job), self.gate.phase == .starting else { return }
                self.cancel(message: "Microphone produced no audio. Check the selected system input.")
            }
        } catch { cancel(message: error.localizedDescription) }
    }

    private func stop() {
        guard let job = gate.id, [.starting, .recording].contains(gate.phase) else { return }
        guard let recorder else { finish(message: "Recording cancelled before microphone readiness."); return }
        guard gate.advance(job, to: .stopping) else { return }
        stopLiveStream()
        maxTimer?.invalidate(); startupTimer?.invalidate(); refresh()
        guard !recorderStopping else { return }
        recorderStopping = true
        recorder.stopAsync { [weak self, weak recorder] error in
            guard let self, self.gate.owns(job) else { return }
            self.recorderStopping = false
            if self.recorder === recorder { self.recorder = nil }
            if let error { self.finish(message: error.localizedDescription); return }
            if self.cancelling { self.finish(message: "Cancelled."); return }
            self.transcribeStoppedRecording(job: job)
        }
    }

    private func transcribeStoppedRecording(job: UUID) {
        guard let dir = directory else { finish(message: "Audio directory missing."); return }
        let audio = dir.appendingPathComponent("recording.wav")
        guard let file = try? AVAudioFile(forReading: audio), file.length > 0 else {
            finish(message: "No usable audio captured."); return
        }
        guard gate.advance(job, to: .transcribing) else { return }
        refresh()
        let transcriber = Transcriber(); self.transcriber = transcriber
        do {
            try transcriber.start(audio: audio, directory: dir, config: jobConfig) { [weak self] result in
                guard let self, self.gate.owns(job) else { return }
                self.transcriber = nil
                if self.cancelling { self.finish(message: "Cancelled."); return }
                switch result {
                case .failure(let error): self.finish(message: error.localizedDescription)
                case .success(nil): self.finish(message: "No speech detected.")
                case .success(let text?):
                    self.lastTranscript = text
                    guard self.gate.advance(job, to: .delivering) else { return }
                    self.refresh(); self.deliverWhenModifiersReleased(text, job: job, attempts: 300)
                }
            }
        } catch { self.transcriber = nil; finish(message: error.localizedDescription) }
    }

    private func deliverWhenModifiersReleased(_ text: String, job: UUID, attempts: Int) {
        guard gate.owns(job), !cancelling else { return }
        let held = CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        if jobConfig.automaticPaste && !held.isEmpty && attempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                self?.deliverWhenModifiersReleased(text, job: job, attempts: attempts - 1)
            }
            return
        }
        var settings = jobConfig
        if !held.isEmpty { settings.automaticPaste = false }
        delivery.deliver(text, config: settings, target: target, changed: false,
                         globalPaste: settings.automaticPaste) { [weak self] message in
            guard let self, self.gate.owns(job) else { return }
            self.finish(message: message, completedTranscript: text)
        }
    }

    private func pollLiveTranscript(job: UUID) {
        guard gate.owns(job), gate.phase == .recording, !livePartialInFlight else { return }
        guard let snapshot = liveSamples.snapshot(minTotal: 6_400, minDeltaFrom: lastPartialSampleCount) else { return }
        livePartialInFlight = true
        lastPartialSampleCount = snapshot.count
        InProcessEngine.shared.transcribeLiveCaption(snapshot, config: jobConfig) { [weak self] result in
            guard let self else { return }
            self.livePartialInFlight = false
            guard self.gate.owns(job), self.gate.phase == .recording else { return }
            if case .success(let text?) = result, !text.isEmpty {
                self.hud.updateLiveText(text)
            }
        }
    }

    private func stopLiveStream() {
        whisper_live_captions_set_active(false)
        liveTimer?.invalidate()
        liveTimer = nil
        livePartialInFlight = false
        lastPartialSampleCount = 0
        liveSamples.clear()
    }

    private func cancel(message: String = "Cancelled.") {
        guard gate.id != nil else { return }
        cancelling = true; stopLiveStream(); maxTimer?.invalidate(); startupTimer?.invalidate(); hud.hide()
        if let transcriber, transcriber.isRunning {
            feedback(message); transcriber.cancel() // Wait for exit before cleanup/new job.
        } else if let recorder = self.recorder, !recorderStopping {
            recorderStopping = true
            recorder.stopAsync { [weak self] _ in
                guard let self else { return }
                self.recorderStopping = false; self.recorder = nil
                self.finish(message: message)
            }
        } else if recorderStopping {
            feedback(message) // The queued stop callback owns cleanup.
        } else { finish(message: message) }
    }
    private func finish(message: String, completedTranscript: String? = nil) {
        stopLiveStream()
        maxTimer?.invalidate(); startupTimer?.invalidate()
        maxTimer = nil; startupTimer = nil
        // Recorder stop completion owns this point; never delete its audio while
        // engine setup or the writer queue may still be using the job directory.
        self.recorder = nil
        var result = message
        if let directory {
            do { try jobFiles?.remove(directory) }
            catch { result = "Temporary audio cleanup failed. Check \(jobFiles?.root.path ?? "the macOS temporary folder")." }
        }
        directory = nil; transcriber = nil; recorderStopping = false; gate.finish(); target = nil; cancelling = false
        if let completedTranscript {
            hud.complete(transcript: completedTranscript, enabled: jobConfig.showHUD, theme: jobConfig.hudTheme)
        }
        feedback(result); refresh()
        if quitting { NSApp.reply(toApplicationShouldTerminate: true) } else { prepareNextRecorder() }
    }
    private func prepareNextRecorder() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let recorder = NativeRecorder()
        recorder.connectAsync(inputUID: config.inputDeviceUID)
        nextRecorder = recorder
    }

    @objc private func cancelAction() { cancel() }
    @objc private func copyLast() {
        guard let lastTranscript else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(lastTranscript, forType: .string)
        feedback("Last transcript copied.")
    }
    @objc private func openSettings() { settings.show(config) }
    @objc private func recheck() {
        guard gate.phase == .idle, !shortcutRecording else { feedback("Finish recording first."); return }
        bindShortcut()
        if hotkey.isInstalled { feedback("Shortcut enabled. Focus your input and hold \(Shortcut.display(key: config.keyCode, modifiers: config.modifiers)).") }
    }
    @objc private func enableShortcut() {
        guard gate.phase == .idle, !shortcutRecording else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            recheck()
            if !hotkey.isInstalled {
                _ = CGRequestListenEventAccess()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                    NSWorkspace.shared.open(url)
                }
                feedback("Allow Whisper in Input Monitoring, then quit and reopen the app.")
            }
            return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        feedback("Allow Whisper in Accessibility. The shortcut will reconnect automatically.")
    }
    @objc private func permissionHelp() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "Whisper permissions"
        alert.informativeText = "Allow Whisper in System Settings → Privacy & Security → Microphone and Accessibility. Input Monitoring may also be needed. Then choose Recheck Shortcut. Disable the old Pi voice shortcut before testing."
        alert.addButton(withTitle: "Open Accessibility Settings"); alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        shortcutRetryTimer?.invalidate(); shortcutRetryTimer = nil
        hud.hide(immediately: true); hotkey.uninstall()
        InProcessEngine.shared.unloadSync()
        if gate.id != nil && transcriber?.isRunning == true {
            quitting = true; cancel(); return .terminateLater
        }
        cancel(); lastTranscript = nil; return .terminateNow
    }
}

@main
struct WhisperMain {
    static func main() {
        _ = StartupDiagnostics.processEntry
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        if CommandLine.arguments.contains("--permissions-status") {
            print("Accessibility: \(AXIsProcessTrusted() ? "allowed" : "not allowed")")
            print("Input Monitoring: \(CGPreflightListenEventAccess() ? "allowed" : "not allowed")")
            print("Secure keyboard input: \(HotkeyController().secureInputEnabled ? "enabled" : "disabled")")
            let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
            print("Microphone: \(microphone == .authorized ? "allowed" : "not allowed")")
            let probe = HotkeyController()
            print("Global shortcut hook: \(probe.install() ? "available" : "unavailable")")
            probe.uninstall() // No run loop or callbacks: this probe never captures keystrokes.
            return
        }
        let inspectionBundle: String?
        if CommandLine.arguments.contains("--inspect-obsidian") { inspectionBundle = "md.obsidian" }
        else if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--inspect-target" {
            inspectionBundle = CommandLine.arguments[2]
        } else { inspectionBundle = nil }
        if let bundle = inspectionBundle {
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundle }) else {
                print("Target app is not running."); return
            }
            let preparation = TargetSnapshot.prepareAccessibility(for: app)
            print("Accessibility preparation result: \(preparation.map { String($0.rawValue) } ?? "not attempted")")
            // Isolated diagnostic only: allow deferred web-content AX activation.
            // Normal recording never waits here; activation is primed on app focus.
            RunLoop.main.run(until: Date().addingTimeInterval(3))
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.25)
            var focus: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focus)
            if status == .success, let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() {
                let element = unsafeBitCast(focus, to: AXUIElement.self)
                var role: CFTypeRef?, subrole: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
                AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
                print("Focused role: \(role as? String ?? "unavailable"), subrole: \(subrole as? String ?? "none")")
            } else { print("Focused element unavailable (AX status \(status.rawValue)); focus the intended input for a live check.") }
            if let snapshot = TargetSnapshot.capture(), snapshot.bundle == bundle {
                var stable = true
                for _ in 0..<10 {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                    if !snapshot.matchesCurrent() { stable = false }
                }
                let eligible = DeliveryPolicy.mayPaste(automatic: true, changed: false, sameTarget: stable,
                    editable: snapshot.editable, terminal: snapshot.terminal, bestEffort: false)
                print("Editable editor: \(snapshot.editable); focus stable for one second: \(stable)")
                print("Automatic-paste eligibility: \(eligible ? "available" : "copy-only fallback")")
            }
            return // Structural metadata only: never reads note text or posts keys.
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render-hud" {
            do { try RecordingHUD().renderPreview(to: URL(fileURLWithPath: CommandLine.arguments[2])); print("HUD preview passed transparent-surround and geometry checks.") }
            catch { fputs("HUD preview failed: \(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--render-hud-theme",
           let theme = HUDTheme(rawValue: CommandLine.arguments[2]),
           let state = HUDVisualState(rawValue: CommandLine.arguments[3]) {
            do {
                try RecordingHUD().renderPreview(to: URL(fileURLWithPath: CommandLine.arguments[4]),
                                                 theme: theme, state: state)
                print("HUD theme preview rendered: \(theme.rawValue) (\(state.rawValue)).")
            } catch { fputs("HUD theme preview failed: \(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--self-test-capture") {
            do { try NativeRecorder.verifyCapture(); print("Capture regression test passed.") }
            catch { fputs("Capture test failed: \(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--self-test-microphone") {
            do { try NativeRecorder.verifyMicrophone(); print("Microphone test passed.") }
            catch { fputs("Microphone test failed: \(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--self-test-inference") {
            InferenceSmokeTest.run()
            return
        }
        if CommandLine.arguments.contains("--self-test-shortcut") {
            do { try SettingsController.verifyShortcutRecorder(); print("Shortcut recorder smoke test passed.") }
            catch { fputs("Shortcut recorder test failed: \(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render-settings" {
            do { try SettingsController().renderPreview(to: URL(fileURLWithPath: CommandLine.arguments[2])) }
            catch { fputs("Settings preview failed: \(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        let delegate = AppDelegate(); application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
