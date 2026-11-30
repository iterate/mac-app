import AVFoundation
import AppKit
import ApplicationServices
import Record
import ScreenCaptureKit
import SpeechText
import SwiftUI
import VoiceMeetCore

/// What the capture's row of the one pill (`Pill`) shows.
@MainActor
final class CapturePill: ObservableObject {
    @Published var text = ""
    /// The mind the capture goes into, by its address: the pill shows its face.
    @Published var mind: String?
    @Published var startedAt: Date?
    /// The part of the bytes that went up, while the capture is sent.
    @Published var progress: Double?
    var send: () -> Void = {}
    var discard: () -> Void = {}

    /// Room for the dot, the clock and the two buttons while it records, the face, the bar, the
    /// words: at least a dictation's width, so that a dictation that becomes a capture keeps its size.
    var width: CGFloat {
        let controls: CGFloat = startedAt == nil ? 60 : 250
        let face: CGFloat = mind == nil ? 0 : 26
        let bar: CGFloat = progress == nil ? 0 : 110
        return min(max(controls + face + bar + CGFloat(text.count * 8), Pill.dictationWidth), 760)
    }
}

/// A CAPTURE, made by the person: ⌥⇧S, then talk, click and draw (hold ⇧ and move the mouse: no
/// button), then ⌥⇧S again.
/// The gesture is Scrawl's, by Kit Langton (github.com/kitlangton/scrawl).
///
/// A capture is a folder with `capture.json` and the files it names. `capture.json` holds the
/// OBSERVATIONS, each with its time in milliseconds from the start: the screen (a movie), the voice,
/// the window in front (the app, its title, a browser's page, its accessibility tree), each click
/// and each ink mark with the accessibility element under it, and sharp pictures of the display at
/// those moments. The ink is on the screen, so the movie and the pictures show it.
///
/// The voice is put into words while the person talks: the microphone's sound goes to the one
/// transcriber (`Transcriber`, use `capture`: OpenAI when it can be reached, else the local model,
/// with the word list of the capture's mind), and each final segment, with its times from the
/// capture's start, goes to the uploader at each pause.
///
/// The job `capture` of the capture's mind's `MindBridge` (`bridge/capture.mjs`) runs beside the
/// capture from its start: it puts each picture into the mind as soon as it exists, and the rest at
/// the end, as files under `/captures/<id>/`, and answers the text that goes to the clipboard. The
/// capture holds that bridge until it is sent, so it ends on its own mind after a switch.
@available(macOS 15.0, *)
@MainActor
final class Capture: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    /// The voice, while the capture is on: the app's one microphone stream (`MicStream`, the
    /// dictation's own), into the recognizer with its time from the capture's start and into
    /// `voice.m4a`. No second microphone opens, so a dictation that becomes a capture hears on with
    /// no gap. Used on its queue alone.
    private final class Voice: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.iterate.capture.voice")
        private var recognizer: SpeechListening?
        /// The capture's start, in Unix seconds: the clock of the ink and the clicks.
        private var zero: Double = 0
        private var url: URL?
        private var file: AVAudioFile?
        /// When the file's first sample was heard, in ms from the start, and how many it has.
        private var firstMs = 0
        private var written = 0
        private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(SpeechStretch.rate), channels: 1, interleaved: false)!

        func begin(zero: Double, url: URL, recognizer: SpeechListening) {
            self.zero = zero
            self.url = url
            self.recognizer = recognizer
            file = nil
            written = 0
        }

        func take(_ frame: MicFrame) {
            guard let recognizer else { return }
            let seconds = frame.time - zero
            // a frame heard a moment before the press counts from the start
            recognizer.push(frame.samples, at: seconds > -1 && seconds < Capture.maximumSeconds + 60 ? max(0, seconds) : nil)
            write(frame.samples, at: seconds)
        }

        private func write(_ samples: [Float], at seconds: Double) {
            guard let url, !samples.isEmpty else { return }
            if file == nil {
                let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.format.sampleRate, AVNumberOfChannelsKey: 1]
                file = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                guard file != nil else { return self.url = nil }
                firstMs = max(0, Int(seconds * 1000))
            }
            guard let file, let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            if (try? file.write(from: buffer)) != nil { written += samples.count }
        }

        /// The voice ends: the file is closed. Its time in ms from the start, or nil with no sound.
        func close() -> (from: Int, to: Int)? {
            recognizer = nil
            url = nil
            defer { file = nil }
            guard file != nil, written > 0 else { return nil }
            return (firstMs, firstMs + written * 1000 / SpeechStretch.rate)
        }
    }

    static let folder = AppEnvironment.current.folder.appendingPathComponent("captures")
    /// A capture ends by itself after this long.
    nonisolated static let maximumSeconds = 600.0

    /// Where the capture is: one at a time.
    private var phase = CapturePhase.idle
    /// It is on: from the press that starts it (the ink and the clicks at once, the movie a moment
    /// later) to the press that ends it.
    var isRunning: Bool { phase.isOn }
    /// The last capture's outcome, for the panel.
    private(set) var lastLine: String?
    /// The last capture failed: the panel draws its line in orange.
    private(set) var lastFailed = false
    var onChange: () -> Void = {}
    /// The session of the mind this Mac is lent to now (`Lend.sessionChanged`).
    var session: MindSession?
    /// The guide to a permission of macOS (the app's delegate has it).
    var allow: (Permission) -> Void = { _ in }
    /// Writes a text where the cursor is (the dictation's ⌘V).
    var paste: (String) -> Void = { _ in }
    /// The one transcriber, and the word list of a mind.
    var transcriber: Transcriber?
    var words: (String?) -> WordList = { _ in .empty }

    private let log = AppLog("capture")
    /// The capture's row of the one pill (`Pill`).
    private var pill: CapturePill { Pill.shared.capture }
    private var id = ""
    private var folder = Capture.folder
    private var zero = Date()
    private var screen: NSScreen?
    private var stream: SCStream?
    /// The movie of the stream that runs: its end, or the fallback's, is this capture's alone.
    private var recording: ObjectIdentifier?
    private var movieFallback: Task<Void, Never>?
    private var observations: [[String: Any]] = []
    private var displayID: CGDirectDisplayID = 0
    private var pictures = 0
    private var lastPictureAt = Date.distantPast
    /// The bridge of the capture's mind, while its job runs.
    private var bridge: MindBridge?
    /// The bridge each capture holds, by its id, until its job ends: an earlier capture may still
    /// be sent while a new one runs.
    private var holding: [String: MindBridge] = [:]
    private let voice = Voice()
    /// The recognizer of this capture's voice, and how many of its segments the uploader has.
    private var recognizer: SpeechListening?
    /// The model that the transcriber's rule picked at the start: the transcript's `by`.
    private var heardBy = SpeechModel.default.id
    private var segmentsSent = 0
    private var isVoiceDone = false
    /// The session at this capture's start: its manifest, its pill and its upload go with it until
    /// it ends, whatever the Mac is lent to then.
    private var pinned: MindSession?
    /// The clipboard's change count after this capture's text went there: a later text of the same
    /// capture takes its place only while the person copied nothing else.
    private var copiedAt: Int?
    private var moveMonitor: Any?
    private var marks = 0
    /// The numbered pictures an agent looks at: one for each mark and each click, cut out of the
    /// display's picture around it.
    private var panels: [[String: Any]] = []
    private var panelsAsked = 0
    /// Every picture that is still being taken: the end waits for them.
    private var pictureTasks: [Task<Void, Never>] = []
    /// What a numbered picture shows. `box` and `click` are points of the display from its top left.
    private struct Panel {
        let n: Int
        let did: String
        let from: Int
        let t: Int
        let box: CGRect
        var click: CGPoint?
        var on: [String: Any]?
    }
    /// ⇧ alone is held: its way is a stroke. Each hold of ⇧ arms it at its press; ⌘, ⌥ or ⌃
    /// during the hold (⌥⇧S itself) disarms it until ⇧ is let go.
    private var isInkArmed = false
    /// ⇧ was down at the last modifier change.
    private var shiftHeld = false
    /// When the press that started it came, and whether its first ink point came yet: for the log.
    private var pressedAt = Date()
    private var firstInk = true
    /// The ms from the start at which the movie's first frame came (`movie` in `capture.json`).
    private var movieAt = 0
    /// An end asked for while the movie opens: whether it sends. It comes once the movie runs.
    private var pendingEnd: Bool?
    private var voiceSubscription: MicSubscription?
    /// The voice file's time, once the voice ended.
    private var voiceSpan: (from: Int, to: Int)?
    private var trees = 0
    private var windowKey = ""
    private var overlay: NSPanel?
    private var ink: InkView?
    private var timer: Timer?
    private var clickMonitor: Any?
    private var flagsMonitor: Any?
    /// A launch of an app whose windows are never shown: the movie's filter leaves it out too.
    private var launches: NSObjectProtocol?
    private var finished: CheckedContinuation<Void, Never>?
    /// A read of the window in front is under way on the Accessibility queue: the next waits.
    private var isReadingWindow = false
    /// A dictation kept on became this capture (README, "Dictation becomes a capture"): fn ends
    /// it, and its text is written where the cursor is.
    private var byDictation = false
    /// The words the dictation heard before this capture, once they came: its first segment.
    private var before: String?
    private var pasted = false
    /// ⏎ ended this capture: its text goes to iterate, not where the cursor is.
    private var sendsToMind = false
    /// A capture's text goes to iterate as an input (`MindInput.sendDirect`), with the capture's id.
    var sendToMind: (_ text: String, _ capture: String) -> Void = { _, _ in }

    /// The next press of fn ends this capture, and Esc discards it: a dictation became it.
    var takesFn: Bool { byDictation && phase.isOn }

    /// Whether a dictation kept on can become a capture now.
    var canStartFromDictation: Bool { phase == .idle && Permission.screenRecording.isGranted }

    /// ⇧ down in a dictation kept on, `at` the time the tap heard it: the capture is on in this
    /// pass, and the ⇧ held draws.
    func startFromDictation(at pressed: Date) {
        guard canStartFromDictation else { return }
        byDictation = true
        before = nil
        pasted = false
        sendsToMind = false
        begin(at: pressed)
    }

    /// The pill's line while a capture records.
    private static func drawsLine(byDictation: Bool) -> String {
        byDictation ? "⇧ draws · fn pastes · ⏎ iterate" : "⇧ and move draws · ⌥⇧S sends"
    }

    /// The dictation's words before this capture. False when no capture that a dictation became
    /// starts or runs: the dictation writes them itself.
    func saidBefore(_ text: String) -> Bool {
        guard takesFn || (byDictation && phase == .ending) else { return false }
        before = text
        sendBefore()
        return true
    }

    /// The words before, as the capture's first segment: at its start, with no time of their own.
    private func sendBefore() {
        guard let before, !before.isEmpty else { return }
        upload(["segment": ["t": 0, "to": 0, "text": before, "words": [] as [Any], "before": true] as [String: Any]])
    }

    /// Esc, in a capture that a dictation became: end it and send nothing.
    func discardFromEsc() {
        guard takesFn else { return }
        finish(send: false)
    }

    /// ⏎, in a capture that a dictation became: end and send, and its text goes to iterate.
    func sendFromReturn() {
        guard takesFn else { return }
        sendsToMind = true
        finish(send: true)
    }

    /// fn, in a capture that a dictation became: end and send.
    func endFromFn() {
        guard takesFn else { return }
        finish(send: true)
    }

    /// The end, now, or once the movie runs when it still opens.
    private func finish(send: Bool) {
        if phase == .opening { return pendingEnd = send }
        Task { @MainActor in await end(send: send) }
    }

    /// For `ui.state` on the control socket.
    func controlState() -> [String: Any] {
        [
            "running": isRunning, "phase": "\(phase)", "pillVisible": Pill.shared.isShown(.capture), "pill": pill.text, "lastLine": lastLine ?? NSNull(),
            // the pill is in no picture and no movie of the screen
            "pillShared": Pill.shared.isShown(.capture) && Pill.shared.isShared,
        ]
    }

    /// ⌥⇧S: start, or end and send.
    func toggle() {
        switch phase.toggle {
        case .start:
            byDictation = false
            begin(at: Date())
        case .end: finish(send: true)
        case .nothing: log.info("capture: \(phase), the key waits")
        }
    }

    // MARK: - Start

    /// The ink's window, made while a dictation is kept on and ordered out: a ⇧ only orders it in.
    private var prepared: (overlay: NSPanel, ink: InkView, display: CGDirectDisplayID)?
    /// The list of the screen's windows and apps, fetched while a dictation is kept on.
    private var preparedContent: (content: SCShareableContent, at: Date)?

    /// While a dictation is kept on (`wanted`): the ink's window for the display under the pointer,
    /// and the screen's list. No stream runs before the ⇧: a dictation alone shows no recording.
    /// Not wanted: both go.
    func prepare(_ wanted: Bool) {
        guard phase == .idle else { return }
        guard wanted, Permission.screenRecording.isGranted, let screen = Self.screenUnderPointer, let display = Self.displayID(of: screen) else {
            prepared = nil
            preparedContent = nil
            return
        }
        if prepared?.display != display { prepared = makeOverlay(on: screen).map { ($0.overlay, $0.ink, display) } }
        guard preparedContent.map({ Date().timeIntervalSince($0.at) > Self.contentKeeps }) ?? true else { return }
        preparedContent = nil
        Task { @MainActor in
            // its own windows too, ordered out: the movie's filter keeps the ink's
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false), self.prepared != nil, self.phase == .idle else { return }
            self.preparedContent = (content, Date())
        }
    }

    /// The screen's list is used for this long: an app opened later is left out of the movie by
    /// a fresh one (`refilter`).
    private static let contentKeeps = 3.0

    private static var screenUnderPointer: NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// The capture is on, in this pass and before any wait. On the way from the press to the
    /// first ink point there is only this: the ink's window (made ahead) in front, the ink armed
    /// with the pointer's place as its first point, drawn and flushed, and the pointer watched.
    /// Everything else (the pill, the voice, the uploader, the folder, the movie) comes in the
    /// main queue's next turn, and nothing waits for the movie. `pressed`: when the key came.
    private func begin(at pressed: Date) {
        guard phase == .idle else { return }
        guard Permission.screenRecording.isGranted else { return allow(.screenRecording) }
        guard let screen = Self.screenUnderPointer, let displayID = Self.displayID(of: screen) else { return onChange() }
        let ready = prepared.flatMap { $0.display == displayID ? ($0.overlay, $0.ink) : nil } ?? makeOverlay(on: screen)
        prepared = nil
        guard let ready else { return onChange() }
        phase = .opening
        pressedAt = pressed
        zero = pressed
        self.screen = screen
        self.displayID = displayID
        firstInk = true
        overlay = ready.0
        ink = ready.1
        OffScreen.orderFront(ready.0) { ready.0.orderFrontRegardless() }
        // a ⇧ held since the press draws at once (a dictation's); ⌥⇧S's waits for a ⇧ of its own
        let flags = NSEvent.modifierFlags.intersection([.shift, .option, .command, .control])
        shiftHeld = flags.contains(.shift)
        isInkArmed = flags == .shift
        if isInkArmed { addInkPoint() }
        ready.1.displayIfNeeded()
        CATransaction.flush()
        let inFront = Self.ms(since: pressed)
        watch()
        id = "\(Self.stamp.string(from: pressed).replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: ""))-\(String(format: "%04x", UInt16.random(in: 0...UInt16.max)))"
        folder = Self.folder.appendingPathComponent(id)
        pinned = session
        observations = []
        pictures = 0
        lastPictureAt = .distantPast
        marks = 0
        panels = []
        panelsAsked = 0
        pictureTasks = []
        trees = 0
        windowKey = ""
        isReadingWindow = false
        movieAt = 0
        pendingEnd = nil
        voiceSpan = nil
        let capture = id
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.id == capture, self.isRunning else { return }
                self.settle(on: screen, pressed: pressed, inFront: inFront)
            }
        }
    }

    private static let stamp = ISO8601DateFormatter()

    /// The rest of the start, after the ink is on: the pill, the voice, the uploader, the window in
    /// front, the first picture, then the movie and the old captures' cleanup off the main actor's way.
    private func settle(on screen: NSScreen, pressed: Date, inFront: Int) {
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("pictures"), withIntermediateDirectories: true)
        say(Self.drawsLine(byDictation: byDictation), startedAt: zero)
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        let microphone = CapturePhase.microphone(hasOwnHome: AppEnvironment.current.hasOwnHome, isAuthorized: status == .authorized, isUndetermined: status == .notDetermined)
        startVoice(microphone)
        startUploader()
        if byDictation { sendBefore() }
        observeWindow()
        picture("start", after: 0.3)
        let content = preparedContent.flatMap { Date().timeIntervalSince($0.at) <= Self.contentKeeps ? $0.content : nil }
        preparedContent = nil
        Task { @MainActor in await openMovie(content: content) }
        log.info("capture \(id) is on: the ink's window in front \(inFront) ms after the press (\(isInkArmed ? "⇧ draws" : "⇧ waits")), the rest at \(Self.ms(since: pressed)) ms, on \"\(screen.localizedName)\", \(configuration(of: screen)), voice \(microphone == .off ? AppEnvironment.current.hasOwnHome ? "off: a home of its own" : "off: no Microphone permission" : "from the app's microphone")")
        onChange()
        // A capture stays on this Mac for an agent here to read, for 7 days: the old ones go, off the start's way.
        let folder = Self.folder
        Task.detached(priority: .utility) {
            for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                if let changed = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, changed < Date().addingTimeInterval(-7 * 86_400) {
                    try? FileManager.default.removeItem(at: old)
                }
            }
        }
    }

    private static func ms(since date: Date) -> Int { Int(Date().timeIntervalSince(date) * 1000) }

    /// The pointer, the clicks, ⇧, the apps that open and the tick, while the capture is on.
    private func watch() {
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated { self?.clicked() }
        }
        // Ink needs no button: while ⇧ alone is held, the pointer's way is a stroke.
        moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            let flags = event.modifierFlags.intersection([.shift, .option, .command, .control])
            MainActor.assumeIsolated { self?.moved(flags) }
        }
        // a hold of ⇧ starts a stroke at its press and ends it at its release (macOS tells a global
        // monitor so with Accessibility; each move and the tick look too)
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags.intersection([.shift, .option, .command, .control])
            MainActor.assumeIsolated { self?.modifiersChanged(flags) }
        }
        launches = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let bundle = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated { if ExcludeList().excludes(bundle) { self?.refilter() } }
        }
        timer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The monitors, the tick and the ink's window go.
    private func unwatch() {
        timer?.invalidate()
        timer = nil
        for monitor in [clickMonitor, moveMonitor, flagsMonitor] { if let monitor { NSEvent.removeMonitor(monitor) } }
        clickMonitor = nil
        moveMonitor = nil
        flagsMonitor = nil
        if let launches { NSWorkspace.shared.notificationCenter.removeObserver(launches) }
        launches = nil
        hideOverlay()
    }

    /// The movie of the display, after the capture is on: the screen's list (the one fetched ahead
    /// when it is fresh), the filter, the stream. Its first frame's time is `movie` in `capture.json`.
    private func openMovie(content prepared: SCShareableContent?) async {
        let capture = id, displayID = displayID
        do {
            var content = prepared
            if content == nil { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
            guard capture == id, phase == .opening else { return }
            guard let content, let display = content.displays.first(where: { $0.displayID == displayID }) else { return abandon("That display is not connected.") }
            let listed = Self.ms(since: pressedAt)
            let filter = Screen.filter(of: display, in: content, onlyOwn: ownWindows)
            let configuration = SCStreamConfiguration()
            // a small movie: the pictures are the sharp part
            let scale = min(CGFloat(filter.pointPixelScale), 1600 / filter.contentRect.width)
            configuration.width = Int(filter.contentRect.width * scale)
            configuration.height = Int(filter.contentRect.height * scale)
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 10)
            configuration.showsCursor = true
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            let recording = SCRecordingOutputConfiguration()
            recording.outputURL = folder.appendingPathComponent("screen.mp4")
            recording.outputFileType = .mp4
            recording.videoCodecType = .hevc
            let output = SCRecordingOutput(configuration: recording, delegate: self)
            try stream.addRecordingOutput(output)
            try await stream.startCapture()
            guard capture == id, phase == .opening else {
                try? await stream.stopCapture()
                return
            }
            self.stream = stream
            self.recording = ObjectIdentifier(output)
            phase = .running
            movieAt = now
            observe("movie", at: movieAt, ["file": "screen.mp4"])
            log.info("capture \(id): the movie runs \(movieAt) ms after the press (the screen's list at \(listed) ms, \(prepared == nil ? "fetched now" : "fetched ahead"))")
            // an app opened since the list was fetched ahead is left out too
            if prepared != nil { refilter() }
            onChange()
        } catch {
            guard capture == id, phase == .opening else { return }
            return abandon("The recording did not start: \(AppLog.describe(error))")
        }
        if let send = pendingEnd {
            pendingEnd = nil
            await end(send: send)
        }
    }

    /// The movie did not open: the capture ends, and nothing is sent.
    private func abandon(_ reason: String) {
        unwatch()
        voiceSubscription?.cancel()
        voiceSubscription = nil
        _ = endVoice(send: false)
        upload(["discard": true])
        bridge = nil
        phase = .idle
        byDictation = false
        pendingEnd = nil
        fail(reason)
    }

    /// This app's windows that the movie and the pictures show: the ink's alone.
    private var ownWindows: Set<CGWindowID> {
        Set([overlay].compactMap { $0.map { CGWindowID($0.windowNumber) } })
    }

    /// An app whose windows are never shown was opened: the movie leaves it out from now.
    private func refilter() {
        guard isRunning, let stream else { return }
        let displayID = displayID, own = ownWindows
        Task { @MainActor in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                let display = content.displays.first(where: { $0.displayID == displayID })
            else { return }
            try? await stream.updateContentFilter(Screen.filter(of: display, in: content, onlyOwn: own))
        }
    }

    private func configuration(of screen: NSScreen) -> String {
        "\(Int(screen.frame.width)) × \(Int(screen.frame.height)) points at \(screen.backingScaleFactor)x"
    }

    // MARK: - While it runs

    /// Milliseconds since the start.
    private var now: Int { max(0, Int(Date().timeIntervalSince(zero) * 1000)) }

    private func observe(_ kind: String, at t: Int? = nil, _ fields: [String: Any?]) {
        var observation: [String: Any] = ["t": t ?? now, "kind": kind]
        for (key, value) in fields { if let value { observation[key] = value } }
        observations.append(observation)
    }

    /// Once a second: ⇧ let go with no event seen, the window in front, the longest capture's end.
    private func tick() {
        guard isRunning else { return }
        modifiersChanged(NSEvent.modifierFlags.intersection([.shift, .option, .command, .control]))
        observeWindow()
        if Date().timeIntervalSince(zero) > Self.maximumSeconds { toggle() }
    }

    /// The modifiers now (⇧, ⌘, ⌥, ⌃): a hold of ⇧ alone starts a stroke at its press; its release
    /// or a chord ends it, and a chord disarms the ink until ⇧ is let go.
    private func modifiersChanged(_ flags: NSEvent.ModifierFlags) {
        guard isRunning else { return }
        let held = flags.contains(.shift)
        defer { shiftHeld = held }
        guard held, flags == .shift else {
            isInkArmed = false
            return endStroke()
        }
        guard !shiftHeld else { return }
        isInkArmed = true
        addInkPoint()
    }

    /// A new observation when the app in front, its window's title or its page changes. The app
    /// is asked on the Accessibility queue, one read at a time; a read that ends after its
    /// capture changes nothing.
    private func observeWindow() {
        guard isRunning, !isReadingWindow, let app = Accessibility.App.front, app.pid != ProcessInfo.processInfo.processIdentifier else { return }
        isReadingWindow = true
        let capture = id, trusted = AXIsProcessTrusted(), seen = windowKey, treesSoFar = trees, folder = folder, t = now
        Task { @MainActor in
            let read = try? await Accessibility.read { () -> (key: String, title: String?, url: String?, tree: String?) in
                let (title, url) = trusted ? Accessibility.window(of: app) : (nil, nil)
                let key = [app.bundle, title, url].map { $0 ?? "" }.joined(separator: "\n")
                guard key != seen else { return (key, title, url, nil) }
                // the window as text, for the first few windows: a tree is large
                guard trusted, treesSoFar < 6, let window = try? Accessibility.tree(of: app, maxDepth: 12, maxNodes: 1_500),
                    let data = try? JSONSerialization.data(withJSONObject: window, options: [.sortedKeys])
                else { return (key, title, url, nil) }
                let tree = "accessibility/\(treesSoFar).json"
                try? FileManager.default.createDirectory(at: folder.appendingPathComponent("accessibility"), withIntermediateDirectories: true)
                return (key, title, url, (try? data.write(to: folder.appendingPathComponent(tree))) == nil ? nil : tree)
            }
            guard capture == id else { return }
            isReadingWindow = false
            guard isRunning, let read, read.key != windowKey else { return }
            windowKey = read.key
            if read.tree != nil { trees += 1 }
            observe("window", at: t, ["application": app.name, "bundleIdentifier": app.bundle, "title": read.title, "url": read.url, "accessibilityTree": read.tree])
            if now > 1_000 { picture("window", after: 0.5) }
        }
    }

    /// The pointer moved, with these modifiers. With ⇧ alone held (and armed) it draws.
    private func moved(_ flags: NSEvent.ModifierFlags) {
        guard isRunning else { return }
        modifiersChanged(flags)
        guard isInkArmed else { return endStroke() }
        addInkPoint()
    }

    /// The pointer's place, as a point of the stroke that runs (a new one when none runs).
    private func addInkPoint() {
        let point = NSEvent.mouseLocation
        guard let screen, screen.frame.contains(point) else { return endStroke() }
        ink?.add(x: point.x - screen.frame.minX, y: screen.frame.maxY - point.y, t: now)
        if firstInk {
            firstInk = false
            let ms = Self.ms(since: pressedAt), capture = id
            DispatchQueue.main.async { [weak self] in self?.log.info("capture \(capture): the first ink point \(ms) ms after the press") }
        }
    }

    /// A mark from a script on this Mac: the same stroke as one by hand.
    func mark(_ points: [[Double]]) {
        guard isRunning else { return }
        endStroke()
        for point in points where point.count == 2 { ink?.add(x: point[0], y: point[1], t: now) }
        endStroke()
    }

    private func endStroke() {
        if let stroke = ink?.end() { inked(stroke) }
    }

    /// A sharp picture of the display, now or a moment later, straight to the uploader. At most
    /// 12 for a capture: a mark always gets one, a click or a window only among the first 8 and
    /// not within a second of another.
    private func picture(_ reason: String, after seconds: Double = 0, isMark: Bool = false, shows: ((Int) -> Panel)? = nil) {
        guard pictures < (isMark || reason == "end" ? 12 : 8), isMark || Date().timeIntervalSince(lastPictureAt) > 1 else { return }
        pictures += 1
        lastPictureAt = Date()
        let file = "pictures/\(String(format: "%02d", pictures)).jpg"
        let capture = id
        var panel: Panel?
        if let shows {
            panelsAsked += 1
            panel = shows(panelsAsked)
        }
        pictureTasks.append(
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                await self.takePicture(file, reason, of: capture, panel: panel)
            })
    }

    /// The picture is taken by ScreenCaptureKit, and made a JPEG and written off the main actor.
    private func takePicture(_ file: String, _ reason: String, of capture: String, panel: Panel? = nil) async {
        let t = now
        guard phase.isOn || phase == .ending, capture == id,
            let image = try? await Screen.image(of: displayID, maxWidth: 2_000, onlyOwn: ownWindows)
        else { return }
        let url = folder.appendingPathComponent(file)
        let written = await Task.detached(priority: .userInitiated) { () -> (width: Int, height: Int)? in
            guard let picture = Snapshot.jpeg(of: CIImage(cgImage: image), maxWidth: 2_000), (try? picture.data.write(to: url)) != nil else { return nil }
            return (picture.width, picture.height)
        }.value
        guard capture == id, let written else { return }
        observe("picture", at: t, ["file": file, "reason": reason, "pixelWidth": written.width, "pixelHeight": written.height])
        upload(["put": file])
        if let panel, let screen { await cut(panel, from: image, picture: file, display: screen.frame.size) }
    }

    /// One numbered picture: the part of the display around a mark or a click, with its number in
    /// the corner. The box is twice the mark's size and at least 640 × 400 points, so that what is
    /// near the mark can be read. Drawn and written off the main actor.
    private func cut(_ panel: Panel, from image: CGImage, picture: String, display: CGSize) async {
        let capture = id
        let file = "\(panel.n).jpg"
        let url = folder.appendingPathComponent(file)
        let (n, box, click) = (panel.n, panel.box, panel.click)
        let isWritten = await Task.detached(priority: .userInitiated) { Self.drawCut(n, box: box, click: click, from: image, display: display, to: url) }.value
        guard isWritten, capture == id else { return }
        var entry: [String: Any] = ["n": panel.n, "did": panel.did, "from": panel.from, "t": panel.t, "file": file, "picture": picture]
        // What was under it, when the app in front names it in a few words (a terminal answers its whole text).
        if let on = panel.on, let words = (on["title"] ?? on["description"]) as? String, !words.isEmpty, words.count <= 60 {
            entry["on"] = "“\(words)”"
        }
        panels.append(entry)
        upload(["put": file])
    }

    private nonisolated static func drawCut(_ n: Int, box: CGRect, click: CGPoint?, from image: CGImage, display: CGSize, to url: URL) -> Bool {
        let scale = CGFloat(image.width) / display.width
        let size = CGSize(width: min(display.width, max(640, box.width * 2)), height: min(display.height, max(400, box.height * 2)))
        let origin = CGPoint(
            x: max(0, min(display.width - size.width, box.midX - size.width / 2)),
            y: max(0, min(display.height - size.height, box.midY - size.height / 2)))
        // a CGImage counts from its top left, as the box does
        guard let part = image.cropping(to: CGRect(x: origin.x * scale, y: origin.y * scale, width: size.width * scale, height: size.height * scale).integral),
            let context = CGContext(
                data: nil, width: part.width, height: part.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        let height = CGFloat(part.height)
        context.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        if let click {
            // a click leaves no ink: a ring says where it was
            context.setStrokeColor(CGColor(red: 1, green: 0.1, blue: 0.1, alpha: 1))
            context.setLineWidth(5)
            context.strokeEllipse(in: CGRect(x: (click.x - origin.x) * scale - 16, y: height - (click.y - origin.y) * scale - 16, width: 32, height: 32))
        }
        let badge = CGRect(x: 0, y: height - 56, width: 64, height: 56)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(badge)
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 40, nil)
        let number = CTLineCreateWithAttributedString(
            NSAttributedString(string: String(n), attributes: [.font: font as Any, .foregroundColor: CGColor(gray: 1, alpha: 1)]))
        let bounds = CTLineGetBoundsWithOptions(number, .useGlyphPathBounds)
        context.textPosition = CGPoint(x: badge.midX - bounds.midX, y: badge.midY - bounds.midY)
        CTLineDraw(number, context)
        guard let numbered = context.makeImage(), let jpeg = Snapshot.jpeg(of: CIImage(cgImage: numbered), maxWidth: 2_000) else { return false }
        return (try? jpeg.data.write(to: url)) != nil
    }

    /// All the numbered pictures on one: an agent reads it first. Two in a row, each 780 pixels
    /// wide. Drawn and written off the main actor.
    private func writeSheet() async {
        let files = panels.sorted { ($0["n"] as? Int ?? 0) < ($1["n"] as? Int ?? 0) }.compactMap { $0["file"] as? String }.map(folder.appendingPathComponent)
        let sheet = folder.appendingPathComponent("sheet.jpg")
        let isWritten = await Task.detached(priority: .userInitiated) { Self.drawSheet(of: files, to: sheet) }.value
        if isWritten { upload(["put": "sheet.jpg"]) }
    }

    private nonisolated static func drawSheet(of files: [URL], to url: URL) -> Bool {
        let cells = files.compactMap { file -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard cells.count > 1 else { return false }
        let cellWidth: CGFloat = 780, gap: CGFloat = 6
        let heights = cells.map { CGFloat($0.height) * cellWidth / CGFloat($0.width) }
        let rows = stride(from: 0, to: cells.count, by: 2).map { heights[$0..<min($0 + 2, cells.count)].max() ?? 0 }
        let size = CGSize(width: cellWidth * 2 + gap * 3, height: rows.reduce(gap) { $0 + $1 + gap })
        guard
            let context = CGContext(
                data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        context.setFillColor(CGColor(gray: 0.13, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        var top = gap
        for (index, cell) in cells.enumerated() {
            let column = CGFloat(index % 2)
            context.draw(cell, in: CGRect(x: gap + column * (cellWidth + gap), y: size.height - top - heights[index], width: cellWidth, height: heights[index]))
            if index % 2 == 1 { top += rows[index / 2] + gap }
        }
        guard let sheet = context.makeImage(), let jpeg = Snapshot.jpeg(of: CIImage(cgImage: sheet), maxWidth: 2_000) else { return false }
        return (try? jpeg.data.write(to: url)) != nil
    }

    /// A click in another app (a global monitor sees no click in this app's own windows).
    private func clicked() {
        guard isRunning, let screen, screen.frame.contains(NSEvent.mouseLocation) else { return }
        let point = NSEvent.mouseLocation
        let place = CGPoint(x: point.x - screen.frame.minX, y: screen.frame.maxY - point.y)
        let t = now
        // the end waits for this: the click's element, then its picture
        pictureTasks.append(
            Task { @MainActor in
                let on = await self.element(at: point)
                self.observe("click", at: t, ["x": Int(place.x), "y": Int(place.y), "on": on])
                self.picture("click", after: 0.4) { Panel(n: $0, did: "clicked", from: t, t: t, box: CGRect(origin: place, size: .zero), click: place, on: on) }
            })
    }

    private func inked(_ stroke: InkView.Stroke) {
        guard let screen, let first = stroke.points.first, let last = stroke.points.last else { return }
        marks += 1
        let mark = marks
        let xs = stroke.points.map(\.x), ys = stroke.points.map(\.y)
        // the middle of the mark, as a point of the whole desktop with its origin at the bottom left
        let middle = CGPoint(x: screen.frame.minX + (xs.min()! + xs.max()!) / 2, y: screen.frame.maxY - (ys.min()! + ys.max()!) / 2)
        let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        let points = stroke.points.map { [Int($0.x), Int($0.y), $0.t] }
        // the end waits for this: the mark's element, then its picture
        pictureTasks.append(
            Task { @MainActor in
                let on = await self.element(at: middle)
                self.observe("ink", at: first.t, ["to": last.t, "mark": mark, "points": points, "on": on])
                self.picture("mark \(mark)", after: 0.15, isMark: true) { Panel(n: $0, did: "drew", from: first.t, t: last.t, box: box, on: nil) }
            })
    }

    /// The accessibility element of the app in front at a point of the desktop: its role, title
    /// and value. Asked on the Accessibility queue; nil for an app whose windows are never read.
    private func element(at point: CGPoint) async -> [String: Any]? {
        guard AXIsProcessTrusted(), let app = Accessibility.App.front, let primary = NSScreen.screens.first else { return nil }
        // Accessibility counts from the top left of the first display
        let place = CGPoint(x: point.x, y: primary.frame.maxY - point.y)
        return try? await Accessibility.read { Accessibility.Handed(value: Accessibility.element(of: app, at: place)) }.value
    }

    // MARK: - End

    private func end(send: Bool) async {
        guard phase == .running else { return }
        // from here a press does nothing until the last line went to the job
        phase = .ending
        defer { phase = .idle }
        let voiceEnds = endVoice(send: send)
        endStroke()
        // every mark and click has its picture before the ink goes (a click's own picture is
        // asked after its element: the list grows while it is waited for)
        while !pictureTasks.isEmpty {
            let tasks = pictureTasks
            pictureTasks = []
            for task in tasks { await task.value }
        }
        let durationMs = now
        if send {
            // The last picture, with the ink still on the screen. It is the one numbered picture
            // of a capture with no mark and no click: the whole display.
            pictures += 1
            let whole = panels.isEmpty ? screen.map { Panel(n: 1, did: "the screen at the end", from: 0, t: durationMs, box: CGRect(origin: .zero, size: $0.frame.size)) } : nil
            await takePicture("pictures/\(String(format: "%02d", pictures)).jpg", "end", of: id, panel: whole)
            await writeSheet()
            // The text is on the clipboard now: nothing below is waited for.
            if (try? writeManifest(durationMs: durationMs)) != nil { upload(["copy": true]) }
        }
        unwatch()
        onChange()
        if let stream {
            // the movie is whole once its recording output says so; a stream that fails says it
            // too, and after 5 s the end goes on without it. Each is this stream's alone.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                finished = continuation
                let recording = recording
                movieFallback = Task { @MainActor in
                    try? await stream.stopCapture()
                    guard (try? await Task.sleep(nanoseconds: 5_000_000_000)) != nil else { return }
                    if let recording { self.movieIsWhole(recording) }
                }
            }
        }
        stream = nil
        recording = nil
        guard send else {
            upload(["discard": true])
            bridge = nil
            try? FileManager.default.removeItem(at: folder)
            log.info("capture \(id): discarded by the person")
            return say("Discarded", for: 2)
        }
        say(copiedAt == nil ? "Sending…" : "Copied: paste it to an agent", progress: 0)
        guard await writeBundle(durationMs: durationMs) else {
            // the files stay on this Mac, and the job ends
            upload(["discard": true])
            bridge = nil
            return fail("The capture was not written. It is in \(folder.path)", keep: true)
        }
        guard bridge != nil else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(folder.path, forType: .string)
            return fail("No mind is set up. The capture is in \(folder.path)", keep: true)
        }
        // the last words before the end: `heard` goes before `finish`
        await voiceEnds?.value
        upload(["finish": true])
    }

    /// The movie's own end, or its stream's failure, or the fallback: of the recording `of` alone.
    private func movieIsWhole(_ of: ObjectIdentifier) {
        guard of == recording else { return }
        movieFallback?.cancel()
        movieFallback = nil
        finished?.resume()
        finished = nil
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        let output = ObjectIdentifier(recordingOutput)
        Task { @MainActor in self.movieIsWhole(output) }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        let words = AppLog.describe(error)
        let output = ObjectIdentifier(recordingOutput)
        Task { @MainActor in
            guard output == self.recording else { return }
            self.log.error("capture \(self.id): the recording failed: \(words)")
            self.movieIsWhole(output)
        }
    }

    /// The stream ended by itself (the display went away, macOS stopped it): the capture ends with what it has.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let words = AppLog.describe(error)
        let ended = ObjectIdentifier(stream)
        Task { @MainActor in
            guard let current = self.stream, ObjectIdentifier(current) == ended else { return }
            self.log.error("capture \(self.id): the stream stopped: \(words)")
            if self.isRunning { await self.end(send: true) }
        }
    }

    /// Cuts the voice out of the movie, and writes `capture.json` again with both. A part that
    /// fails (a movie that does not read, a voice that is not cut) is left out and logged: the
    /// pictures and the movie stay, and the rest goes. False when `capture.json` itself was not
    /// written.
    private func writeBundle(durationMs: Int) async -> Bool {
        let movie = AVURLAsset(url: folder.appendingPathComponent("screen.mp4"))
        var movieMs: Int?
        do {
            movieMs = Int(try await movie.load(.duration).seconds * 1000)
        } catch {
            log.error("capture \(id): screen.mp4 does not read: \(AppLog.describe(error))")
        }
        // the movie starts a moment after the capture: its frames count from `movieAt`
        if let movieMs { observe("screen", at: movieAt, ["to": movieAt + movieMs, "file": "screen.mp4"]) }
        if let voiceSpan { observe("voice", at: voiceSpan.from, ["to": voiceSpan.to, "file": "voice.m4a"]) }
        do {
            try writeManifest(durationMs: max(durationMs, movieAt + (movieMs ?? 0)))
        } catch {
            log.error("capture \(id): capture.json was not written: \(AppLog.describe(error))")
            return false
        }
        log.info("capture \(id): \(durationMs / 1000) s, \(observations.count) observations, \(pictures) pictures, \(marks) marks")
        return true
    }

    /// `capture.json`: every observation with its time, and the numbered pictures. Written twice:
    /// at the end for the text, and again when the movie is whole.
    private func writeManifest(durationMs: Int) throws {
        let frame = screen?.frame ?? .zero
        let displayName: String = screen?.localizedName ?? ""
        let displayScale: CGFloat = screen?.backingScaleFactor ?? 1
        let iso = ISO8601DateFormatter()
        let manifest: [String: Any] = [
            "schema": 1,
            "capture": id,
            "startedAt": iso.string(from: zero),
            "endedAt": iso.string(from: zero.addingTimeInterval(Double(durationMs) / 1000)),
            "durationMs": durationMs,
            // the voice is heard on this Mac while the person talks
            "microphone": Permission.microphone.isGranted,
            "panels": panels.sorted { ($0["n"] as? Int ?? 0) < ($1["n"] as? Int ?? 0) },
            "by": [
                "adapter": ["name": "mac-app", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""],
                "device": pinned?.name ?? Host.current().localizedName ?? "",
                "method": "person",
            ],
            // points of the desktop; an ink point and a click count from this display's top left
            "display": [
                "name": displayName, "scale": displayScale,
                "frame": ["x": Int(frame.minX), "y": Int(frame.minY), "w": Int(frame.width), "h": Int(frame.height)],
            ],
            "observations": observations.sorted { ($0["t"] as? Int ?? 0) < ($1["t"] as? Int ?? 0) },
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent("capture.json"))
    }

    /// The job starts with the capture: on its mind's connection it gets the upload links while the
    /// person talks.
    private func startUploader() {
        copiedAt = nil
        guard let pinned else { return bridge = nil }
        let bridge = MindBridge.of(pinned)
        let capture = id
        holding[capture] = bridge
        self.bridge = bridge
        bridge.on("capture") { [weak self, weak bridge] line in
            guard let self, let bridge else { return }
            self.uploaderSaid(line, from: bridge)
        }
        bridge.hold("capture \(capture)")
        upload(["folder": folder.path, "heardBy": heardBy])
    }

    /// One step of this capture's job.
    private func upload(_ fields: [String: Any]) {
        var line = fields
        line["capture"] = id
        bridge?.send("capture", line)
    }

    /// A capture's job ended, or its process did: its bridge is let go.
    private func letGo(_ capture: String) {
        holding.removeValue(forKey: capture)?.release("capture \(capture)")
    }

    /// The listening of the capture's voice, from its start: the transcriber's, with the word list
    /// of the capture's mind. Each final segment goes to the uploader at once.
    private func startVoice(_ microphone: CapturePhase.Microphone) {
        segmentsSent = 0
        isVoiceDone = false
        recognizer = nil
        voiceSubscription?.cancel()
        voiceSubscription = nil
        switch microphone {
        case .off: return
        case .ask:
            // macOS asks the person; the voice starts when they allow it
            let capture = id
            AVCaptureDevice.requestAccess(for: .audio) { isGranted in
                DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in if isGranted, let self, self.id == capture, self.isRunning { self.startVoice(.on) } } }
            }
            return
        case .on: break
        }
        guard let transcriber else { return }
        let capture = id
        let (recognizer, model) = transcriber.listening(.capture, words: words(pinned?.mind)) { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.id == capture { self?.heard(event) } } }
        }
        heardBy = model.id
        self.recognizer = recognizer
        recognizer.start()
        let voice = self.voice, zero = self.zero.timeIntervalSince1970, url = folder.appendingPathComponent("voice.m4a")
        voice.queue.async { voice.begin(zero: zero, url: url, recognizer: recognizer) }
        do {
            // the one microphone stream: a dictation's, when one becomes this capture, so no device opens again
            voiceSubscription = try MicStream.shared.listen { [weak self] event in
                switch event {
                case .frame(let frame): voice.queue.async { voice.take(frame) }
                case .failed(let reason): DispatchQueue.main.async { MainActor.assumeIsolated { self?.log.error("capture \(capture): the microphone: \(reason)") } }
                }
            }
        } catch {
            log.error("capture \(id): the microphone did not start: \(AppLog.describe(error))")
        }
        log.info("capture \(id): the voice is heard by \(model.id) (\(transcriber.current.route.why.words))")
    }

    private func heard(_ event: SpeechRecognizer.Event) {
        switch event {
        case .segment(let segment):
            guard !isVoiceDone else { return }
            upload(["segment": segment.transcriptEntry])
            segmentsSent += 1
        case .partial(let said):
            // what was just heard, while the capture runs: the sign that the microphone hears the person
            if isRunning, !said.text.isEmpty { say("…" + said.text.suffix(44), startedAt: zero) }
        case .note(let note):
            log.info("capture \(id): voice: \(note)")
        case .failed(let reason):
            log.error("capture \(id): voice: \(reason)")
        case .loading, .ready:
            break
        }
    }

    /// The most seconds the end waits for the last words: a model that still comes over the network.
    static let voiceWait = 120.0

    /// The voice ends with the capture. Sent: the answer is the task of its last segments and then
    /// `heard` (with no voice, `heard` alone), each with this capture's id; the end awaits it
    /// before `finish`, so the bridge has every word before the movie. Discarded: nil.
    private func endVoice(send: Bool) -> Task<Void, Never>? {
        voiceSubscription?.cancel()
        voiceSubscription = nil
        // the file is whole before the bundle is written
        voiceSpan = voice.queue.sync { [voice] in voice.close() }
        let recognizer = self.recognizer
        self.recognizer = nil
        guard send else {
            recognizer?.cancel()
            return nil
        }
        let capture = id
        return Task { @MainActor in
            if let recognizer {
                let segments = await recognizer.finish(within: Self.voiceWait)
                if segments == nil { self.log.error("capture \(capture): the last words did not come within \(Int(Self.voiceWait)) s") }
                // the end holds the capture until this ends: the id is still this one's
                guard self.id == capture else { return }
                self.isVoiceDone = true
                for segment in (segments ?? []).dropFirst(self.segmentsSent) { self.upload(["segment": segment.transcriptEntry]) }
            }
            guard self.id == capture else { return }
            // a dictation's last words before the capture: at most 5 s more
            for _ in 0..<100 where self.byDictation && self.before == nil {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard self.id == capture else { return }
            self.upload(["heard": true])
        }
    }

    /// `copy` is the text for the clipboard: with the mind's paths, or this Mac's with `failed`.
    private func uploaderSaid(_ line: [String: Any], from bridge: MindBridge) {
        if line["exited"] != nil {
            // every capture on that process ends; the one that runs now says so
            for (capture, held) in holding where held === bridge { letGo(capture) }
            guard self.bridge === bridge else { return }
            self.bridge = nil
            return fail("Not sent: the uploader ended. The capture is in \(folder.path)", keep: true)
        }
        guard let capture = line["capture"] as? String else { return }
        if line["done"] != nil || line["failed"] != nil || line["discarded"] != nil { letGo(capture) }
        // a line of an earlier capture changes nothing here
        guard capture == id, self.bridge === bridge else { return }
        let mind = pinned?.mind ?? "the mind"
        if let progress = line["progress"] as? Double, pill.progress != nil { pill.progress = progress }
        if let text = line["copy"] as? String, copiedAt == nil || copiedAt == NSPasteboard.general.changeCount {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copiedAt = NSPasteboard.general.changeCount
            if line["failed"] == nil {
                log.info("capture \(id): \(text.count) characters copied")
                // a capture that a dictation became: its text where the cursor is, or to iterate
                // after ⏎, once
                if byDictation, !pasted {
                    pasted = true
                    if sendsToMind {
                        say("Sent to iterate", progress: pill.progress)
                        sendToMind(text, id)
                    } else {
                        say("Copied: paste it to an agent", progress: pill.progress)
                        paste(text)
                    }
                } else {
                    say("Copied: paste it to an agent", progress: pill.progress)
                }
            }
        }
        if let reason = line["failed"] as? String {
            self.bridge = nil
            fail("Not sent to \(mind): \(reason.prefix(200)). The capture is in \(folder.path)", keep: true)
        } else if line["done"] != nil {
            self.bridge = nil
            log.info("capture \(id): sent to \(mind) as /captures/\(id)/")
            // The folder stays: an agent on this Mac reads the pictures from it.
            lastLine = "Sent to \(mind) at \(Lend.clock(Date())), and copied"
            lastFailed = false
            say(sendsToMind ? "Sent to iterate" : "Copied: paste it to an agent", for: 3)
            onChange()
        }
    }

    private func fail(_ reason: String, keep: Bool = false) {
        log.error("capture \(id): \(reason)")
        if !keep { try? FileManager.default.removeItem(at: folder) }
        lastLine = reason
        lastFailed = true
        say(reason, for: 8)
        onChange()
    }

    // MARK: - The overlay and the pill

    private func panel(_ frame: NSRect, level: Int) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: level)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }

    /// A clear window over the whole display, for the ink, ordered out. Every click goes through it.
    private func makeOverlay(on screen: NSScreen) -> (overlay: NSPanel, ink: InkView)? {
        let overlay = panel(screen.frame, level: NSWindow.Level.statusBar.rawValue)
        overlay.ignoresMouseEvents = true
        let ink = InkView(frame: NSRect(origin: .zero, size: screen.frame.size))
        overlay.contentView = ink
        return (overlay, ink)
    }

    private func hideOverlay() {
        overlay?.orderOut(nil)
        overlay = nil
        ink = nil
    }

    /// The one pill at the bottom of the display (`Pill`), where a dictation's is: what the capture
    /// does now. With `seconds`, it goes away after them.
    private func say(_ text: String, startedAt: Date? = nil, progress: Double? = nil, for seconds: Double? = nil) {
        pill.text = text
        pill.mind = pinned?.mind
        pill.startedAt = startedAt
        pill.progress = progress
        pill.send = { [weak self] in self?.send() }
        pill.discard = { [weak self] in Task { @MainActor in await self?.end(send: false) } }
        Pill.shared.show(.capture, width: pill.width, on: screen, takesClicks: true)
        guard let seconds else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            // a newer line stays
            if self?.pill.text == text { Pill.shared.hide(.capture) }
        }
    }

    /// The pill's Send: as ⌥⇧S, or as fn for a capture that a dictation became.
    private func send() {
        if byDictation { endFromFn() } else { toggle() }
    }
}

/// The capture's row of the one pill (`PillView`): the face, the dot and the clock while it
/// records, the line, the bar while it is sent, Discard and Send.
struct CapturePillRow: View {
    @ObservedObject var pill: CapturePill
    /// A drawing's clock: the time since the start at that moment, with no timer.
    var now: Date?

    var body: some View {
        HStack(spacing: 10) {
            if let mind = pill.mind { MindAvatar(mind: mind, size: 22) }
            if let startedAt = pill.startedAt {
                Circle().fill(Theme.live).frame(width: 9, height: 9)
                Group {
                    if let now {
                        let seconds = max(0, Int(now.timeIntervalSince(startedAt)))
                        Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                    } else {
                        Text(startedAt, style: .timer)
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
            }
            Text(pill.text).lineLimit(1).truncationMode(.middle)
            if let progress = pill.progress {
                ProgressView(value: min(max(progress, 0), 1)).progressViewStyle(.linear).controlSize(.small).tint(Theme.t2).frame(width: 90)
            }
            if pill.startedAt != nil {
                Spacer(minLength: 0)
                Button("Discard", action: pill.discard).buttonStyle(FillButtonStyle()).accessibilityIdentifier("capture.discard")
                Button("Send", action: pill.send).buttonStyle(FillButtonStyle(prominent: true)).accessibilityIdentifier("capture.send")
            }
        }
        .padding(.leading, pill.mind == nil ? 15 : 7)
        .padding(.trailing, pill.startedAt == nil ? 15 : 5)
    }
}

/// The ink: red strokes along the pointer's way. A stroke goes away 4 seconds after its end.
private final class InkView: NSView {
    /// Points of the display from its top left, each with its time in milliseconds.
    struct Stroke {
        var points: [(x: CGFloat, y: CGFloat, t: Int)]
        var isEnded = false
    }

    private var strokes: [Stroke] = []

    func add(x: CGFloat, y: CGFloat, t: Int) {
        if strokes.last?.isEnded ?? true { strokes.append(Stroke(points: [])) }
        strokes[strokes.count - 1].points.append((x, y, t))
        needsDisplay = true
    }

    /// A shorter way is no mark (⇧ for a capital letter), as Scrawl decides.
    static let shortest: CGFloat = 6

    /// Ends the stroke that runs, and answers it. A way under `shortest` points is no mark: nil.
    func end() -> Stroke? {
        guard let stroke = strokes.last, !stroke.isEnded else { return nil }
        let length = zip(stroke.points, stroke.points.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        guard length >= Self.shortest else {
            strokes.removeLast()
            needsDisplay = true
            return nil
        }
        strokes[strokes.count - 1].isEnded = true
        let endedAt = stroke.points.last?.t ?? 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.strokes.removeAll { $0.isEnded && ($0.points.last?.t ?? 0) <= endedAt }
            self?.needsDisplay = true
        }
        return stroke
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setStroke()
        for stroke in strokes {
            let path = NSBezierPath()
            path.lineWidth = 4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            for (index, point) in stroke.points.enumerated() {
                let place = NSPoint(x: point.x, y: bounds.height - point.y)
                if index == 0 { path.move(to: place) } else { path.line(to: place) }
            }
            path.stroke()
        }
    }
}

extension CapturePill {
    /// The pill while a capture records, 15 s after its start, with the last words heard, light and
    /// dark: `capture-pill-<tone>.png` in `folder` (`--render-capture <folder>`).
    @MainActor
    static func render(to folder: URL) -> Bool {
        _ = NSApplication.shared
        Rendering.fixFaces()
        let shared = Pill(drawing: .capture)
        let pill = shared.capture
        pill.text = "…and this is slow"
        pill.mind = Rendering.minds[0].mind
        pill.startedAt = Rendering.now.addingTimeInterval(-15)
        var drawn = true
        for (dark, tone) in [(false, "light"), (true, "dark")] {
            // around it, the see-through panel's margin
            let view = PillView(pill: shared, now: Rendering.now)
                .frame(width: pill.width, height: Pill.height)
                .padding(12)
            drawn = Rendering.png(of: view, dark: dark, to: folder.appendingPathComponent("capture-pill-\(tone).png")) && drawn
        }
        return drawn
    }
}
