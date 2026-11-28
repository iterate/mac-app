@testable import SpeechText
import VoiceMeetCore
import XCTest

/// A stand-in for Oruk Fourier: it hears the whole stretch at each pass, and says so. Each pass is
/// kept with its kind, its length and its time; a pass takes `takes` seconds.
private final class FakeFourier: SpeechEngine, @unchecked Sendable {
    struct Pass {
        let final: Bool
        let seconds: Double
        let at: Date
    }

    private let lock = NSLock()
    private var list: [Pass] = []
    let takes: Double
    var passes: [Pass] { lock.withLock { list } }

    init(takes: Double = 0) {
        self.takes = takes
    }

    func hear(_ samples: [Float], final: Bool) async throws -> Heard {
        lock.withLock { list.append(Pass(final: final, seconds: Double(samples.count) / Double(SpeechStretch.rate), at: Date())) }
        if takes > 0 { try await Task.sleep(nanoseconds: UInt64(takes * 1e9)) }
        return Heard(text: samples.contains { abs($0) > 0.05 } ? "heard \(samples.count / SpeechStretch.rate) s" : "")
    }
}

/// A clock that a test moves.
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0
    var now: Double {
        get { lock.withLock { seconds } }
        set { lock.withLock { seconds = newValue } }
    }
}

private func loud(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { 0.3 * sin(Float($0) * 0.2) } }

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SpeechRecognizer.Event] = []
    func add(_ event: SpeechRecognizer.Event) { lock.withLock { events.append(event) } }
    var partials: [String] { lock.withLock { events.compactMap { if case .partial(let said) = $0 { return said.text } else { return nil } } } }
    var notes: [String] { lock.withLock { events.compactMap { if case .note(let note) = $0 { return note } else { return nil } } } }
}

/// Talks for `seconds` in pieces of 0.1 s at the clock's pace, as a microphone does.
/// Pushes `seconds` of sound in steps of 0.1 s. The answer is the seconds it really took: on a
/// busy machine each sleep runs over, and a pace of once a second then fits more passes.
@discardableResult
private func talk(_ listening: SpeechListening, seconds: Double) async -> Double {
    let start = Date()
    for _ in 0..<Int(seconds * 10) {
        listening.push(loud(0.1))
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return Date().timeIntervalSince(start)
}

final class PacedEngineTests: XCTestCase {
    func testAPartialPassRunsAtMostOnceASecondAndAFinalAtOnce() async throws {
        let clock = Clock()
        let model = FakeFourier()
        let paced = PacedEngine(model, now: { clock.now })
        let stretch = loud(3)

        var heard = try await paced.hear(Array(stretch.prefix(8_000)), final: false)
        XCTAssertEqual(heard.text, "heard 0 s")
        // 0.4 s later, the same stretch: the last pass's text, and no pass
        clock.now = 0.4
        heard = try await paced.hear(Array(stretch.prefix(14_400)), final: false)
        XCTAssertEqual(heard.text, "heard 0 s")
        XCTAssertEqual(model.passes.count, 1)
        // a second after the last one: a pass
        clock.now = 1.0
        heard = try await paced.hear(Array(stretch.prefix(24_000)), final: false)
        XCTAssertEqual(heard.text, "heard 1 s")
        // the stretch ends: the final runs at once, whatever the time
        clock.now = 1.2
        heard = try await paced.hear(stretch, final: true)
        XCTAssertEqual(heard.text, "heard 3 s")
        XCTAssertEqual(model.passes.map(\.final), [false, false, true])
        // the next stretch before its turn: nothing new, never the last stretch's text
        clock.now = 1.6
        heard = try await paced.hear(loud(0.5), final: false)
        XCTAssertEqual(heard.text, "")
        clock.now = 2.2
        heard = try await paced.hear(loud(0.6), final: false)
        XCTAssertEqual(heard.text, "heard 0 s")
        XCTAssertEqual(model.passes.count, 4)
        XCTAssertEqual(paced.ranPasses, 4)
    }

    func testASlowPassGetsTwiceItsTimeBeforeTheNext() async throws {
        let clock = Clock()
        /// A pass of 0.8 s on the test's clock.
        final class Slow: SpeechEngine, @unchecked Sendable {
            let clock: Clock
            init(_ clock: Clock) { self.clock = clock }
            func hear(_ samples: [Float], final: Bool) async throws -> Heard {
                clock.now += 0.8
                return Heard(text: "slow \(samples.count)")
            }
        }
        let paced = PacedEngine(Slow(clock), now: { clock.now })
        _ = try await paced.hear(loud(1), final: false)
        // it started at 0 and took 0.8 s: the next partial pass is at 1.6 s, not at 1 s
        clock.now = 1.2
        let early = try await paced.hear(loud(2), final: false)
        XCTAssertEqual(early.text, "slow 16000")
        clock.now = 1.6
        let next = try await paced.hear(loud(2), final: false)
        XCTAssertEqual(next.text, "slow 32000")
    }

    /// The recognizer asks each 0.4 s; with Fourier's pace the model hears the growing stretch at
    /// most once a second, then once at the end.
    func testTheRecognizerHearsTheGrowingStretchAtMostOnceASecondThenOnceAtTheEnd() async {
        let model = FakeFourier(takes: 0.05)
        let heard = Events()
        let recognizer = SpeechRecognizer(model: .fourier2b, words: .empty, engine: { PacedEngine(model) }) { heard.add($0) }
        recognizer.start()
        let took = await talk(recognizer, seconds: 3.5)
        let segments = await recognizer.finish()
        XCTAssertEqual(segments.map(\.text), ["heard 3 s"])
        let partials = model.passes.filter { !$0.final }
        XCTAssertGreaterThanOrEqual(partials.count, 2, "the pill gets words while the speaker talks")
        // once a second at most, over the seconds the talk really took (3.5 s gives 4)
        XCTAssertLessThanOrEqual(partials.count, Int(took) + 1, "talked for \(took) s")
        for (before, after) in zip(partials, partials.dropFirst()) {
            XCTAssertGreaterThanOrEqual(after.at.timeIntervalSince(before.at), 0.95)
            XCTAssertGreaterThan(after.seconds, before.seconds, "each pass hears the stretch so far")
        }
        XCTAssertEqual(model.passes.last?.final, true)
        XCTAssertEqual(model.passes.filter(\.final).count, 1)
        XCTAssertTrue(heard.partials.contains { $0.hasPrefix("heard") })
    }
}

final class FourierChoiceTests: XCTestCase {
    func testFourierIsTheLocalDefaultAndParakeetStandsInUntilItIsOnThisMac() {
        XCTAssertEqual(SpeechModel.default, .fourier2b)
        XCTAssertEqual(SpeechModel.fourier2b.runs, .mlx)
        XCTAssertTrue(SpeechModel.fourier2b.isLocal)
        XCTAssertTrue(SpeechModel.fourier2b.license.contains("non-commercial"))
        let nothing: (SpeechModel) -> Bool = { _ in false }
        let parakeetOnly: (SpeechModel) -> Bool = { $0 == .parakeetV3 }
        let both: (SpeechModel) -> Bool = { $0 == .parakeetV3 || $0 == .fourier2b }
        // a new Mac downloads Fourier at its first use; a Mac that had Parakeet v3 keeps it until then
        XCTAssertEqual(SpeechModel.localDefault(isOnDisk: nothing), .fourier2b)
        XCTAssertEqual(SpeechModel.localDefault(isOnDisk: parakeetOnly), .parakeetV3)
        XCTAssertEqual(SpeechModel.localDefault(isOnDisk: both), .fourier2b)
        XCTAssertEqual(SpeechModel.chosen(nil, isOnline: false, isOnDisk: nothing), .fourier2b)
        XCTAssertEqual(SpeechModel.chosen(nil, isOnline: false, isOnDisk: parakeetOnly), .parakeetV3)
        XCTAssertEqual(SpeechModel.chosen("parakeet-v3", isOnline: false, isOnDisk: both), .parakeetV3, "a stored choice stays")
        XCTAssertEqual(SpeechModel.chosen("gpt-live-transcribe", isOnline: false, isOnDisk: both), .fourier2b)
    }

    /// OpenAI cannot be reached (no token, no key): the local model behind it, Fourier at its pace,
    /// hears what was kept and what came after.
    func testWhenOpenAIFailsFourierHearsItAtItsPace() async {
        let model = FakeFourier(takes: 0.05)
        let heard = Events()
        let transcriber = Transcriber(access: .ownKey({ nil }), engines: .fixed { _, _ in PacedEngine(model) })
        transcriber.set(SpeechRoute(.openAI, .reachable), local: .fourier2b)
        let listening = transcriber.listening(.live, words: .empty) { heard.add($0) }.listening
        listening.start()
        let took = await talk(listening, seconds: 2.5)
        let segments = await listening.finish()
        XCTAssertEqual(segments.map(\.text), ["heard 2 s"])
        XCTAssertTrue(heard.notes.contains { $0.contains("no OpenAI key") && $0.contains("the local model hears it") }, "\(heard.notes)")
        XCTAssertTrue(heard.notes.contains { $0.contains("oruk-fourier-2b is ready") }, "\(heard.notes)")
        // once a second at most, over the seconds the talk really took (2.5 s gives 3)
        XCTAssertLessThanOrEqual(model.passes.filter { !$0.final }.count, Int(took) + 1, "talked for \(took) s")
        XCTAssertEqual(model.passes.filter(\.final).count, 1)
    }

    /// A folder with no files is not ready, and asks for nothing until `prepare`.
    func testAnEmptyFolderIsNotReady() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fourier-\(UUID().uuidString)")
        XCTAssertFalse(FourierRuntime(folder: folder).isReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// A ready folder whose "Python" is a shell script that speaks as `fourier.py` does: ready at
    /// once, and "heard" for each pass. The model's files are sparse, of their sizes.
    private func fakeRuntime() throws -> FourierRuntime {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fourier-\(UUID().uuidString)")
        let runtime = FourierRuntime(folder: folder)
        let files = FileManager.default
        try files.createDirectory(at: runtime.model, withIntermediateDirectories: true)
        for file in FourierRuntime.modelFiles {
            let url = runtime.model.appendingPathComponent(file.name)
            files.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.bytes))
            try handle.close()
        }
        try files.createDirectory(at: runtime.python.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            echo '{"ready": true, "loadSeconds": 0}'
            while read -r line; do
              id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              echo "{\\"id\\": $id, \\"text\\": \\"heard\\", \\"seconds\\": 0}"
            done
            """
        try script.write(to: runtime.python, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.python.path)
        try Data(FourierRuntime.fingerprint.utf8).write(to: folder.appendingPathComponent("ready.json"))
        XCTAssertTrue(runtime.isReady)
        return runtime
    }

    /// `letGo` (`LocalSpeech` unloads it) ends the process once no engine holds it; the next use
    /// starts it again.
    func testALetGoEndsTheProcessAndTheNextUseStartsItAgain() async throws {
        let model = FourierModel(runtime: try fakeRuntime())
        var engine: SpeechEngine? = try await model.engine(words: .empty)
        var isLoaded = await model.isLoaded
        XCTAssertTrue(isLoaded)
        let text = try await engine?.hear(loud(1), final: true).text
        XCTAssertEqual(text, "heard")
        await model.letGo()
        engine = nil
        isLoaded = await model.isLoaded
        XCTAssertFalse(isLoaded, "let go")
        engine = try await model.engine(words: .empty)
        isLoaded = await model.isLoaded
        XCTAssertTrue(isLoaded, "the next use loads it again")
    }
}
