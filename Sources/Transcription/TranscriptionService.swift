import Foundation
import WhisperKit

/// Keeps older segments fixed while allowing the last two segments to be revised.
struct StreamingTranscript {
    private(set) var confirmedText: [String] = []
    private(set) var confirmedEnd: Float = 0

    mutating func update(segments: [(text: String, end: Float)]) -> String {
        let newSegments = segments.filter { $0.end > confirmedEnd }
        let stableCount = max(0, newSegments.count - 2)
        let stable = newSegments.prefix(stableCount)
        let preview = (confirmedText + newSegments.map(\.text)).joined(separator: " ")
        confirmedText.append(contentsOf: stable.map(\.text))
        if let last = stable.last { confirmedEnd = last.end }
        return TranscriptText.clean(preview)
    }
}

enum TranscriptText {
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[.*?\]|\(.*?\)|<\|.*?\|>|[♩♪♫♬♭♮♯]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// OpenAI's Whisper suppresses these by default; WhisperKit leaves that unimplemented
/// (`supressTokens ?? [] // nonSpeechTokens() // TODO`). Without it, speech over music can come
/// back as only ♪ or [Music]: the words are lost before any cleanup can help.
enum NonSpeechTokens {
    private static let singleSymbols: [String] = "\"#()*+/:;<=>@[\\]^_`{|}~「」『』".map { String($0) }
    private static let groupedSymbols: [String] = "<< >> <<< >>> -- --- -( -[ (' (\" (( )) ((( ))) [[ ]] {{ }} ♪♪ ♪♪♪"
        .split(separator: " ").map { String($0) }
    static let symbols: [String] = singleSymbols + groupedSymbols
    static let musicNotes = "♩♪♫♬♭♮♯".map(String.init)

    /// Mirrors whisper/tokenizer.py `non_speech_tokens`.
    static func ids(encode: (String) -> [Int]) -> Set<Int> {
        var ids = Set([encode(" -").first, encode(" '").first].compactMap { $0 })
        for symbol in symbols + musicNotes {
            for tokens in [encode(symbol), encode(" " + symbol)] where !tokens.isEmpty {
                // A multi-token symbol shares pieces with real words, except for music notes.
                if tokens.count == 1 || musicNotes.contains(symbol) { ids.insert(tokens[0]) }
            }
        }
        return ids
    }
}

/// The final pass's text, plus what Whisper returned before cleanup — counts only, never words.
struct FinalDecode {
    let text: String
    let summary: [String: String]

    init(raw: String) {
        text = TranscriptText.clean(raw)
        let rawSpeech = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        summary = ["rawCharacters": String(raw.count),
                   "rawNonSpeechOnly": String(!rawSpeech.isEmpty && text.isEmpty)]
    }
}

/// Whisper's final pass occasionally stops early on real speech and returns less than the live
/// preview already typed; one 34s dictation lost its whole last sentence that way. The final pass
/// may correct words, but never deletes a stretch of speech the user watched appear.
enum FinalTranscript {
    /// Shorter unmatched preview tails are usually preview hallucinations ("Thank you.").
    static let minimumRecoveredWords = 4
    static let alignmentWords = 2
    /// The final pass hears slightly more than the last preview, so look for the live ending near its end.
    static let finalTailSearchWords = 12

    static func reconcile(final: String, live: String) -> (text: String, recoveredWords: Int) {
        let liveWords = SpokenWords.split(live), finalWords = SpokenWords.split(final)
        if finalWords.isEmpty {
            return liveWords.count >= minimumRecoveredWords ? (live, liveWords.count) : (final, 0)
        }
        guard liveWords.count > alignmentWords, finalWords.count >= alignmentWords else { return (final, 0) }
        let liveKeys = liveWords.map(\.key), finalKeys = finalWords.map(\.key)
        let liveEnding = Array(liveKeys.suffix(alignmentWords))
        if lastMatch(of: liveEnding, in: finalKeys, from: max(0, finalKeys.count - finalTailSearchWords)) != nil {
            return (final, 0)
        }
        // Where the final pass stopped, located within the live text.
        guard let end = lastMatch(of: Array(finalKeys.suffix(alignmentWords)), in: liveKeys, from: 0) else { return (final, 0) }
        let missing = liveKeys.count - 1 - end
        guard missing >= minimumRecoveredWords else { return (final, 0) }
        let tail = live[liveWords[end].end...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (final + " " + tail, missing)
    }

    /// Index of the last word of the last occurrence of `pattern` starting at or after `start`.
    private static func lastMatch(of pattern: [String], in words: [String], from start: Int) -> Int? {
        guard !pattern.isEmpty, words.count >= pattern.count else { return nil }
        for first in stride(from: words.count - pattern.count, through: start, by: -1)
        where Array(words[first..<first + pattern.count]) == pattern {
            return first + pattern.count - 1
        }
        return nil
    }
}

actor TranscriptionService {
    private var whisperKit: WhisperKit?
    private var currentModel: String?
    private var streamingTranscript = StreamingTranscript()
    private var nonSpeechTokens: [Int] = []

    private static var modelBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dictation/Models")
    }

    func loadModel(_ model: String) async throws {
        if currentModel == model && whisperKit != nil { return }
        let config = WhisperKitConfig(
            model: model, downloadBase: Self.modelBase, verbose: false,
            prewarm: true, load: true, download: true
        )
        let kit = try await WhisperKit(config)
        whisperKit = kit
        currentModel = model
        if let tokenizer = kit.tokenizer {
            let firstSpecial = tokenizer.specialTokens.specialTokenBegin
            nonSpeechTokens = NonSpeechTokens.ids { tokenizer.encode(text: $0).filter { $0 < firstSpecial } }.sorted()
        } else {
            nonSpeechTokens = []
        }
    }

    func resetStreaming() {
        streamingTranscript = StreamingTranscript()
    }

    func preview(audio: AudioSnapshot, updates: AsyncStream<String>.Continuation? = nil) async throws -> String {
        defer { updates?.finish() }
        guard audio.canTranscribe else { return "" }
        guard let whisperKit else { throw TranscriptionError.modelNotLoaded }
        let options = DecodingOptions(
            task: .transcribe, language: "en", temperatureFallbackCount: 1,
            skipSpecialTokens: true, wordTimestamps: false,
            clipTimestamps: [streamingTranscript.confirmedEnd], supressTokens: nonSpeechTokens, concurrentWorkerCount: 1
        )
        let confirmedPrefix = streamingTranscript.confirmedText.joined(separator: " ")
        let results: [TranscriptionResult] = try await whisperKit.transcribe(
            audioArray: audio.samples, decodeOptions: options,
            callback: { progress in
                // Later windows require segment stitching; their complete results are reconciled below.
                guard progress.windowId == 0, (progress.avgLogprob ?? 0) >= -1 else { return nil }
                let text = TranscriptText.clean(confirmedPrefix + " " + progress.text)
                if !text.isEmpty, text != confirmedPrefix { updates?.yield(text) }
                return nil
            }
        )
        try Task.checkCancellation()
        return streamingTranscript.update(segments: results.flatMap(\.segments).map { ($0.text, $0.end) })
    }

    func transcribe(audio: AudioSnapshot) async throws -> FinalDecode {
        guard audio.canTranscribe else { return FinalDecode(raw: "") }
        guard let whisperKit else { throw TranscriptionError.modelNotLoaded }
        let options = DecodingOptions(
            task: .transcribe, language: "en", skipSpecialTokens: true,
            wordTimestamps: false, supressTokens: nonSpeechTokens, concurrentWorkerCount: 1
        )
        // One final pass includes the tail of the recording and reconciles provisional words.
        let results: [TranscriptionResult] = try await whisperKit.transcribe(
            audioArray: audio.samples, decodeOptions: options
        )
        return FinalDecode(raw: results.map(\.text).joined(separator: " "))
    }
}

enum TranscriptionError: LocalizedError {
    case modelNotLoaded

    var errorDescription: String? { "Whisper model not loaded" }
}
