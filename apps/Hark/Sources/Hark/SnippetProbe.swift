import AVFoundation
import Foundation

/// Command-line check of the meeting hotkey's snippet path against a finished
/// two-channel recording, without recording a meeting or pasting anything:
///
///     Hark --snippet-probe <recording.wav> [end-seconds] [hark.sqlite]
///
/// Takes the `DictationPipeline.meetingSnippetSeconds` ending at
/// `end-seconds` (default: the end of the file), runs them through
/// MeetingProcessor.snippet exactly as a press would, and prints the text
/// that would be pasted plus how long it took. With a database path, voices
/// are named from the people enrolled in it.
enum SnippetProbe {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--snippet-probe") else { return }
        let rest = Array(args[(flag + 1)...])
        guard let path = rest.first else {
            print("usage: Hark --snippet-probe <recording.wav> [end-seconds] [hark.sqlite]")
            exit(2)
        }
        let end = rest.count > 1 ? Double(rest[1]) : nil
        let dbPath = rest.count > 2 ? rest[2] : nil
        Task.detached {
            do {
                try await run(path: path, end: end, dbPath: dbPath)
                exit(0)
            } catch {
                print("snippet probe failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func run(path: String, end: Double?, dbPath: String?) async throws {
        let clip = try loadClip(path: path, end: end)
        print(String(format: "clip: %.1f s", clip.seconds))
        let store = try dbPath.map { try HarkStore.open(path: $0) }
        if let store {
            MeetingProcessor.replacementProvider = { (try? store.listDictionary()) ?? [] }
        }
        let transcriber = try await Transcriber.load()
        // Twice: the first run pays for loading the diarizer models, the
        // second is what a press costs once a recording has warmed them.
        for pass in ["cold", "warm"] {
            let start = ContinuousClock.now
            let lines = try await MeetingProcessor.snippet(
                clip: clip, transcriber: transcriber,
                identify: { voiceprints in
                    guard let store,
                          let found = try? store.identifyVoices(voiceprints: voiceprints)
                    else { return voiceprints.map { _ in nil } }
                    return found.map { match in
                        match.map {
                            SnippetVoiceMatch(
                                name: $0.name, distance: $0.distance, matched: $0.matched)
                        }
                    }
                })
            print(String(
                format: "--- %@: %.0f ms, %d turn(s)", pass,
                (ContinuousClock.now - start).millisecondsValue, lines.count))
            print(MeetingProcessor.render(lines))
        }
    }

    /// The stretch of a 16 kHz two-channel recording (ch0 mic, ch1 system)
    /// that the capture's rolling buffer would have held at `end`.
    private static func loadClip(path: String, end: Double?) throws -> MeetingClip {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        guard format.channelCount == 2, format.sampleRate == MeetingCapture.outputSampleRate else {
            throw ProbeError.unsupported(
                "expected a 16 kHz two-channel Hark recording, got \(format.channelCount) ch at \(Int(format.sampleRate)) Hz")
        }
        let endFrame = min(file.length, end.map { AVAudioFramePosition($0 * format.sampleRate) } ?? file.length)
        let wanted = AVAudioFramePosition(DictationPipeline.meetingSnippetSeconds * format.sampleRate)
        let startFrame = max(0, endFrame - wanted)
        let count = AVAudioFrameCount(max(0, endFrame - startFrame))
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw ProbeError.unsupported("nothing to read at that position")
        }
        file.framePosition = startFrame
        try file.read(into: buffer, frameCount: count)
        guard let data = buffer.floatChannelData else {
            throw ProbeError.unsupported("no float channel data")
        }
        let frames = Int(buffer.frameLength)
        return MeetingClip(
            mic: Array(UnsafeBufferPointer(start: data[0], count: frames)),
            system: Array(UnsafeBufferPointer(start: data[1], count: frames)))
    }

    private enum ProbeError: Error {
        case unsupported(String)
    }
}
