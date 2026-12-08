import AppKit
import ApplicationServices
import Carbon

/// Editors with "Use smart quotes and dashes" rewrite typed punctuation in place: ' becomes ’
/// at the same length and caret. Those are the editor's styling of our text, not a user edit.
enum TypographicEquivalence {
    static func fold(_ character: Character) -> Character {
        switch character {
        case "\u{2018}", "\u{2019}", "\u{201B}": return "'"
        case "\u{201C}", "\u{201D}", "\u{201F}": return "\""
        case "\u{2013}": return "-"
        default: return character
        }
    }

    /// NSTextView turns "--" into an em dash, so that one changes length.
    static func fold(_ text: String) -> String {
        String(text.map(fold)).replacingOccurrences(of: "\u{2014}", with: "--")
    }

    static func equivalent(_ lhs: Character, _ rhs: Character) -> Bool {
        fold(lhs).unicodeScalars.elementsEqual(fold(rhs).unicodeScalars)
    }
}

/// A suffix edit in grapheme clusters, so revisions never split an emoji or combining mark.
struct LiveTextEdit: Equatable {
    let backspaces: Int
    let insertion: String
    let prefixUTF16Count: Int

    /// `previous` is what the field holds, so the kept prefix keeps the editor's own quote style.
    static func between(_ previous: String, and next: String) -> Self {
        let prefix = String(zip(previous, next).prefix { TypographicEquivalence.equivalent($0.0, $0.1) }.map { $0.0 })
        return Self(backspaces: previous.count - prefix.count,
                    insertion: String(next.dropFirst(prefix.count)),
                    prefixUTF16Count: prefix.utf16.count)
    }

    var isEmpty: Bool { backspaces == 0 && insertion.isEmpty }

    func applied(to previous: String) -> String {
        String(previous.prefix(previous.count - backspaces)) + insertion
    }
}

/// Words compared by what was said, ignoring case, punctuation and quote style.
enum SpokenWords {
    static func split(_ text: String) -> [(key: String, end: String.Index)] {
        var words: [(key: String, end: String.Index)] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard !text[index].isWhitespace else { index = text.index(after: index); continue }
            var key = ""
            while index < text.endIndex, !text[index].isWhitespace {
                let character = TypographicEquivalence.fold(text[index])
                if character.isLetter || character.isNumber { key += character.lowercased() }
                index = text.index(after: index)
            }
            words.append((key, index))
        }
        return words
    }

    /// Index of the last word of the last occurrence of `pattern` starting at or after `start`.
    static func lastMatch(of pattern: [String], in words: [String], from start: Int = 0) -> Int? {
        guard !pattern.isEmpty, words.count >= pattern.count, start <= words.count - pattern.count else { return nil }
        for first in stride(from: words.count - pattern.count, through: max(0, start), by: -1)
        where Array(words[first..<first + pattern.count]) == pattern {
            return first + pattern.count - 1
        }
        return nil
    }
}

/// While the user is still speaking, Whisper re-decodes the whole utterance and often restyles
/// words it already produced ("maybe" → "Maybe,") or swaps an earlier word outright. Retyping
/// from there means a burst of 100+ backspaces and keystrokes, which some editors (Amp) mangle:
/// they drop part of it, and the field ends up with a damaged copy of the dictation. Live updates
/// therefore keep earlier words and only revise near the end; the release pass applies the exact text.
enum LiveRevision {
    /// The last few words still take restyling live, so sentence endings look right as you speak.
    static let restyledTailWords = 3
    /// Live revisions never delete more than this; Amp handled ~70 and mangled 117 and 159.
    static let maxLiveBackspaces = 32
    /// Words that must line up before new speech is appended after a far-back revision.
    static let alignmentWords = 2

    static func stabilized(current: String, next: String) -> String {
        let old = SpokenWords.split(current), new = SpokenWords.split(next)
        var kept = 0
        while kept < old.count, kept < new.count, old[kept].key == new[kept].key { kept += 1 }
        kept = min(kept, max(0, old.count - restyledTailWords))
        let candidate = kept > 0 ? String(current[..<old[kept - 1].end]) + String(next[new[kept - 1].end...]) : next
        guard LiveTextEdit.between(current, and: candidate).backspaces > maxLiveBackspaces else { return candidate }
        return continuation(of: current, old: old, in: next, new: new) ?? current
    }

    /// Whisper revised a word too far back to retype live: keep what is typed and append only the
    /// words heard after its ending, allowing the last few words to change. With no shared ending,
    /// leave the field alone until a later preview lines up.
    private static func continuation(of current: String, old: [(key: String, end: String.Index)],
                                     in next: String, new: [(key: String, end: String.Index)]) -> String? {
        let newKeys = new.map(\.key)
        for revisedTail in 0...restyledTailWords {
            let last = old.count - 1 - revisedTail
            guard last >= alignmentWords - 1 else { return nil }
            let ending = old[(last - alignmentWords + 1)...last].map(\.key)
            guard let match = SpokenWords.lastMatch(of: ending, in: newKeys) else { continue }
            let result = String(current[..<old[last].end]) + String(next[new[match].end...])
            if LiveTextEdit.between(current, and: result).backspaces <= maxLiveBackspaces { return result }
        }
        return nil
    }
}

/// Where a field first diverged from what we expected, without recording what was said:
/// letters, digits and whitespace are reported only by class; punctuation by code point.
struct TextSnapshotDifference: Equatable {
    let utf16Offset: Int
    let expected: String
    let observed: String

    init?(expected: String, observed: String) {
        let common = zip(expected, observed).prefix { $0.0.unicodeScalars.elementsEqual($0.1.unicodeScalars) }.map { $0.0 }
        guard common.count < max(expected.count, observed.count) else { return nil }
        utf16Offset = String(common).utf16.count
        self.expected = Self.describe(expected.dropFirst(common.count).first)
        self.observed = Self.describe(observed.dropFirst(common.count).first)
    }

    private static func describe(_ character: Character?) -> String {
        guard let character, let scalar = character.unicodeScalars.first else { return "end" }
        if character.isLetter { return "letter" }
        if character.isNumber { return "digit" }
        if character.isWhitespace { return "whitespace" }
        return String(format: "U+%04X", scalar.value)
    }

    var fields: [String: String] {
        ["firstDifferenceUTF16Offset": String(utf16Offset), "expectedCharacter": expected, "observedCharacter": observed]
    }
}

struct TextTargetSnapshot: Equatable {
    var value: String?
    var selection: NSRange?
}

/// A boundary separator belongs to this dictation, so preview and final revisions share it.
enum DictationSpacing {
    static func prepare(_ text: String, at initial: TextTargetSnapshot,
                        assumeExistingPrecedingText: Bool = false) -> String {
        guard let first = text.first, !first.isWhitespace else { return text }
        if let value = initial.value, let selection = initial.selection {
            // A readable empty field, a selection, or a caret in the middle is
            // authoritative: never apply a continuation hint there.
            guard selection.length == 0, selection.location == value.utf16.count,
                  let previous = value.last, !previous.isWhitespace else { return text }
            return needsSeparator(after: previous, before: first, precedingText: value) ? " " + text : text
        }
        // Some web editors accept keystrokes but deliberately do not expose their
        // field value to Accessibility.  If this is a continuation of a completed
        // dictation in that same app, preserve the expected word boundary.
        if assumeExistingPrecedingText, !".,!?;:)]}…%’”".contains(first) {
            return " " + text
        }
        return text
    }

    private static func needsSeparator(after previous: Character, before first: Character,
                                       precedingText: String) -> Bool {
        // Punctuation attaches to the prior text; opening delimiters and joiners attach to the next word.
        if ".,!?;:)]}…%’”".contains(first) || "([{“‘/\\@#$€£-—".contains(previous) { return false }
        if previous == "\"" || previous == "'" {
            guard let beforeQuote = precedingText.dropLast().last,
                  !beforeQuote.isWhitespace, !"([{“‘".contains(beforeQuote) else { return false }
        }
        return true
    }
}

/// Tracks only this dictation's range, preserving text before and after the initial selection.
struct DictationTextBuffer {
    private(set) var snapshot: TextTargetSnapshot
    private(set) var text = ""
    private let anchor: Int
    private var replacedLength: Int

    init?(snapshot: TextTargetSnapshot) {
        guard let value = snapshot.value, let selection = snapshot.selection,
              selection.location >= 0, selection.length >= 0,
              selection.location <= value.utf16.count,
              selection.length <= value.utf16.count - selection.location else { return nil }
        self.snapshot = snapshot
        anchor = selection.location
        replacedLength = selection.length
    }

    func replacementRange(for edit: LiveTextEdit) -> NSRange {
        NSRange(location: anchor + edit.prefixUTF16Count,
                length: replacedLength - edit.prefixUTF16Count)
    }

    mutating func accept(_ next: String) {
        guard let value = snapshot.value else { return }
        snapshot.value = (value as NSString).replacingCharacters(
            in: NSRange(location: anchor, length: replacedLength), with: next)
        snapshot.selection = NSRange(location: anchor + next.utf16.count, length: 0)
        replacedLength = next.utf16.count
        text = next
    }

    /// UTF-16 offset just past this dictation's text.
    var end: Int { anchor + replacedLength }

    /// Takes whatever the field now holds between the untouched text before and after this
    /// dictation as its text, however an editor damaged it. Nil if anything around it changed.
    func rebased(on observed: TextTargetSnapshot) -> DictationTextBuffer? {
        guard let expected = snapshot.value as NSString?, let actual = observed.value as NSString?,
              observed.selection != nil else { return nil }
        let suffixLength = expected.length - anchor - replacedLength
        let ownedLength = actual.length - anchor - suffixLength
        guard ownedLength >= 0, actual.substring(to: anchor) == expected.substring(to: anchor),
              actual.substring(from: anchor + ownedLength) == expected.substring(from: anchor + replacedLength) else { return nil }
        var buffer = self
        buffer.snapshot = observed
        buffer.replacedLength = ownedLength
        buffer.text = actual.substring(with: NSRange(location: anchor, length: ownedLength))
        return buffer
    }

    /// Accepts the editor restyling this dictation (smart quotes, dashes) only when everything
    /// outside it is untouched and a collapsed caret still sits at its end.
    func adopting(_ observed: TextTargetSnapshot) -> DictationTextBuffer? {
        guard let expected = snapshot.value as NSString?, let actual = observed.value as NSString?,
              let selection = observed.selection, selection.length == 0 else { return nil }
        let suffixLength = expected.length - anchor - replacedLength
        let adoptedLength = actual.length - anchor - suffixLength
        guard adoptedLength >= 0, selection.location == anchor + adoptedLength,
              actual.substring(to: anchor) == expected.substring(to: anchor),
              actual.substring(from: anchor + adoptedLength) == expected.substring(from: anchor + replacedLength) else { return nil }
        let adopted = actual.substring(with: NSRange(location: anchor, length: adoptedLength))
        guard adopted != text, TypographicEquivalence.fold(adopted) == TypographicEquivalence.fold(text) else { return nil }
        var buffer = self
        buffer.snapshot = observed
        buffer.replacedLength = adoptedLength
        buffer.text = adopted
        return buffer
    }
}

enum DirectTextReplacement {
    case applied
    case unsupported
    case uncertain
}

@MainActor
protocol DictationTextTarget: AnyObject {
    var isFocused: Bool { get }
    var supportsDirectReplacement: Bool { get }
    func snapshot() -> TextTargetSnapshot
    func replace(range: NSRange, with text: String, restoring selection: NSRange) -> DirectTextReplacement
    func type(_ edit: LiveTextEdit) async -> Bool
}

/// One session owns its inserted text. Finalization reconciles that text rather than pasting again.
@MainActor
final class LiveTypingSession {
    private let target: any DictationTextTarget
    private var trackedBuffer: DictationTextBuffer?
    private var currentText = ""
    private let originalSelectionText: String
    private let spacingContext: TextTargetSnapshot
    private let assumeExistingPrecedingText: Bool
    private var useKeyboard: Bool
    private var inputMonitor: Any?
    private var safePasteFallback = false
    private var awaitingInitialKeyboardEcho = false
    /// Repairs fix an editor's own damage, never text after the user typed or clicked.
    private var interruptedByUser = false
    private(set) var suspendedReason: String?

    /// Bursts above these got mangled by Amp, so larger edits are typed in confirmed steps.
    static let maxBurstBackspaces = LiveRevision.maxLiveBackspaces
    /// One text key event carries at most 20 UTF-16 units; Amp swapped two of them in one burst.
    static let maxBurstCharacters = 20

    init(target: any DictationTextTarget, preferKeyboard: Bool = true,
         assumeExistingPrecedingText: Bool = false) {
        self.target = target
        useKeyboard = preferKeyboard
        self.assumeExistingPrecedingText = assumeExistingPrecedingText
        let initial = target.snapshot()
        spacingContext = initial
        trackedBuffer = DictationTextBuffer(snapshot: initial)
        DictationDiagnostics.record("target.snapshot.initial", Self.describe(initial))
        if trackedBuffer != nil, let value = initial.value, let selection = initial.selection {
            originalSelectionText = (value as NSString).substring(with: selection)
        } else {
            originalSelectionText = ""
        }
    }

    func cancel() async {
        if !currentText.isEmpty { await update(text: originalSelectionText) }
        end()
    }

    /// `keyCode` raises an Objective-C exception on mouse events, so check the type first.
    /// On the main queue AppKit swallows that exception mid-drain, stalling every MainActor task.
    nonisolated static func isDictationShortcutKey(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.keyCode == 50
    }

    func monitorUserInput() {
        inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == NativeTextTarget.eventTag { return }
            let isShortcutKey = Self.isDictationShortcutKey(event)
            if isShortcutKey, event.modifierFlags.contains(.option) { return }
            let eventType = String(event.type.rawValue)
            Task { @MainActor [weak self] in
                DictationDiagnostics.record("input.observed", ["eventType": eventType,
                    "isShortcutKey": String(isShortcutKey)])
                self?.suspend("Typing or cursor movement interrupted live insertion", byUser: true)
            }
        }
    }

    func end() {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
    }

    func suspend(_ reason: String, byUser: Bool = false) {
        safePasteFallback = false
        if byUser { interruptedByUser = true }
        if suspendedReason == nil {
            suspendedReason = reason
            DictationDiagnostics.record("insertion.suspended", ["reason": reason])
        }
    }

    /// Only retry a final paste after a confirmed no-op, never after a partial live insertion.
    var canPasteFinalText: Bool {
        guard safePasteFallback, currentText.isEmpty, target.isFocused, let trackedBuffer else { return false }
        return target.snapshot() == trackedBuffer.snapshot
    }

    /// `live` updates come from previews while the user is still speaking; they skip restyling
    /// earlier words (see `LiveRevision`). The final pass and cancellation apply text exactly.
    @discardableResult
    func update(text: String, live: Bool = false) async -> Bool {
        var next = preparedText(text)
        if live {
            let stabilized = LiveRevision.stabilized(current: currentText, next: next)
            if stabilized != next {
                DictationDiagnostics.record("insertion.live.restyleDeferred",
                    ["deferredBackspaces": String(LiveTextEdit.between(currentText, and: next).backspaces
                        - LiveTextEdit.between(currentText, and: stabilized).backspaces)])
                next = stabilized
            }
        }
        // The final Whisper pass commonly agrees with the last live preview.  In that
        // case there is nothing left to type, and asking a slow Accessibility client
        // to re-read the field can leave the finishing UI up indefinitely.
        guard next != currentText, !LiveTextEdit.between(currentText, and: next).isEmpty else { return true }
        guard await confirmCurrentSnapshot() else { return false }
        // Confirmation can adopt the editor's restyling, so diff against what the field now holds.
        if live { next = LiveRevision.stabilized(current: currentText, next: next) }
        let edit = LiveTextEdit.between(currentText, and: next)
        guard !edit.isEmpty else { return true }
        if !useKeyboard, target.supportsDirectReplacement, trackedBuffer?.snapshot.selection != nil {
            DictationDiagnostics.record("insertion.direct.attempt", ["characters": String(next.count)])
            switch replaceDirectly(edit) {
            case .confirmed: return true
            case .failed: return false
            case .unsupported: useKeyboard = true
            }
        }
        return await typeInSteps(to: next)
    }

    var canRepair: Bool { !interruptedByUser && trackedBuffer != nil }

    private enum RepairMethod: String { case accessibility, keyboard }

    /// An editor that mangles a burst leaves a damaged copy of this dictation in the field, and live
    /// typing stops. If the user has not typed or clicked and the text around the dictation is
    /// untouched, rewrite just that range: in one Accessibility replacement where the app accepts
    /// it, otherwise with keys from a caret still at the dictation's end. Each attempt is verified.
    func repair(text: String) async -> Bool {
        let next = preparedText(text)
        for method in [RepairMethod.accessibility, .keyboard] {
            guard canRepair, !Task.isCancelled, target.isFocused, let tracked = trackedBuffer else { return false }
            let observed = target.snapshot()
            guard let rebased = tracked.rebased(on: observed) else {
                DictationDiagnostics.record("insertion.repair.refused", ["reason": "surroundingTextChanged"])
                return false
            }
            switch method {
            case .accessibility:
                guard target.supportsDirectReplacement else { continue }
            case .keyboard:
                guard observed.selection == NSRange(location: rebased.end, length: 0) else {
                    DictationDiagnostics.record("insertion.repair.refused", ["reason": "caretNotAtDictationEnd"])
                    continue
                }
            }
            DictationDiagnostics.record("insertion.repair.attempt", ["method": method.rawValue,
                "fieldUTF16Length": String(rebased.text.utf16.count), "expectedUTF16Length": String(tracked.text.utf16.count)])
            trackedBuffer = rebased
            currentText = rebased.text
            suspendedReason = nil
            safePasteFallback = false
            let edit = LiveTextEdit.between(currentText, and: next)
            let repaired: Bool
            if edit.isEmpty {
                repaired = true
            } else {
                switch method {
                case .accessibility: repaired = replaceDirectly(edit) == .confirmed
                case .keyboard: repaired = await typeInSteps(to: next)
                }
            }
            if repaired {
                DictationDiagnostics.record("insertion.repair.confirmed", ["method": method.rawValue])
                return true
            }
        }
        return false
    }

    private enum DirectOutcome { case confirmed, failed, unsupported }

    private func replaceDirectly(_ edit: LiveTextEdit) -> DirectOutcome {
        guard let trackedBuffer, let selection = trackedBuffer.snapshot.selection else { return .unsupported }
        switch target.replace(range: trackedBuffer.replacementRange(for: edit), with: edit.insertion, restoring: selection) {
        case .applied:
            var expected = trackedBuffer
            expected.accept(edit.applied(to: currentText))
            let observed = target.snapshot()
            if observed != expected.snapshot, let adopted = expected.adopting(observed) {
                recordAdoption(expected: expected.snapshot, observed: observed)
                expected = adopted
            }
            guard observed == expected.snapshot else {
                DictationDiagnostics.record("insertion.direct.unconfirmed", Self.describe(observed))
                DictationDiagnostics.record("insertion.direct.expected", Self.describe(expected.snapshot))
                // A reported AX success can be ignored by an app. Do not paste a second copy.
                suspend("The app did not confirm the text update")
                safePasteFallback = currentText.isEmpty && observed == trackedBuffer.snapshot
                return .failed
            }
            self.trackedBuffer = expected
            currentText = expected.text
            DictationDiagnostics.record("insertion.direct.confirmed")
            return .confirmed
        case .unsupported:
            guard target.snapshot() == trackedBuffer.snapshot else {
                suspend("The target changed while switching insertion methods")
                return .failed
            }
            return .unsupported
        case .uncertain:
            suspend("The app could not confirm the text selection")
            return .failed
        }
    }

    /// Intermediate texts on the way to `next`, each one burst away from the one before. A step
    /// either deletes or types, never both: Amp applied a burst's last backspace after the text
    /// that followed it, leaving a stray character mid-sentence and stopping live typing.
    static func keyboardSteps(from current: String, to next: String) -> [String] {
        let edit = LiveTextEdit.between(current, and: next)
        let kept = current.count - edit.backspaces
        var steps: [String] = []
        var remaining = edit.backspaces
        while remaining > 0 {
            remaining -= min(remaining, maxBurstBackspaces)
            steps.append(String(current.prefix(kept + remaining)))
        }
        let base = String(current.prefix(kept)), insertion = Array(edit.insertion)
        var inserted = 0
        while inserted < insertion.count {
            inserted = min(insertion.count, inserted + maxBurstCharacters)
            steps.append(base + String(insertion[..<inserted]))
        }
        return steps
    }

    /// Typing a step and confirming it before the next means a mangled burst stops typing
    /// before more is built on it, and stays small enough for a repair to fix.
    private func typeInSteps(to next: String) async -> Bool {
        let steps = Self.keyboardSteps(from: currentText, to: next)
        for (index, step) in steps.enumerated() {
            guard await typeStep(to: step) else { return false }
            // Without readback there is no echo to wait for; give the editor a moment instead.
            if trackedBuffer == nil, index < steps.count - 1 {
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return false }
            }
        }
        return true
    }

    private func typeStep(to step: String) async -> Bool {
        let edit = LiveTextEdit.between(currentText, and: step)
        guard !edit.isEmpty else { return true }
        let resulting = edit.applied(to: currentText)
        let isInitialEmptyCaret = currentText.isEmpty && trackedBuffer?.snapshot.selection == NSRange(location: 0, length: 0)
        DictationDiagnostics.record("insertion.keyboard.attempt", ["backspaces": String(edit.backspaces),
            "characters": String(edit.insertion.count)])
        guard await target.type(edit) else {
            suspend("Keyboard text insertion failed")
            safePasteFallback = currentText.isEmpty && trackedBuffer.map { target.snapshot() == $0.snapshot } == true
            return false
        }
        awaitingInitialKeyboardEcho = isInitialEmptyCaret
        trackedBuffer?.accept(resulting)
        currentText = resulting
        DictationDiagnostics.record("insertion.keyboard.posted")
        // Some editors read back their placeholder once emptied, so a step that deletes the whole
        // dictation cannot be confirmed: give the editor a moment, and let the next step verify.
        if resulting.isEmpty, trackedBuffer?.snapshot.value?.isEmpty == true {
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return false }
            return suspendedReason == nil
        }
        return await confirmCurrentSnapshot(settle: true)
    }

    /// Keyboard events and accessibility readback are asynchronous in many editors.
    /// Wait for acknowledgment instead of interpreting a delayed echo as a user edit.
    /// With `settle`, the field must still match on a second read: an editor that briefly shows
    /// our text and then rewrites it from stale state must stop live typing, not be typed over.
    private func confirmCurrentSnapshot(settle: Bool = false) async -> Bool {
        let lastAttempt = 6
        var matchedOnce = false
        for attempt in 0...lastAttempt {
            guard !Task.isCancelled, suspendedReason == nil else { return false }
            guard target.isFocused else {
                suspend("The target field lost focus")
                return false
            }
            guard trackedBuffer != nil else { return true }
            if acknowledge(target.snapshot()) {
                if !settle || matchedOnce { return true }
                matchedOnce = true
            } else {
                if matchedOnce { DictationDiagnostics.record("target.snapshot.revertedAfterEcho") }
                matchedOnce = false
                if attempt == lastAttempt, let trackedBuffer {
                    let observed = target.snapshot()
                    DictationDiagnostics.record("target.snapshot.changed", Self.describe(observed)
                        .merging(Self.difference(expected: trackedBuffer.snapshot, observed: observed)) { $1 })
                    DictationDiagnostics.record("target.snapshot.expected", Self.describe(trackedBuffer.snapshot))
                    suspend("The target text or cursor changed")
                    return false
                }
            }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
        }
        return false
    }

    /// Whether the field holds exactly this dictation's text, adopting the editor's own restyling.
    private func acknowledge(_ observed: TextTargetSnapshot) -> Bool {
        guard let trackedBuffer else { return true }
        if observed == trackedBuffer.snapshot {
            awaitingInitialKeyboardEcho = false
            return true
        }
        if let adopted = trackedBuffer.adopting(observed) {
            recordAdoption(expected: trackedBuffer.snapshot, observed: observed)
            self.trackedBuffer = adopted
            currentText = adopted.text
            awaitingInitialKeyboardEcho = false
            return true
        }
        if awaitingInitialKeyboardEcho, !currentText.isEmpty, let echoed = observed.value,
           TypographicEquivalence.fold(echoed) == TypographicEquivalence.fold(currentText),
           observed.selection == NSRange(location: echoed.utf16.count, length: 0) {
            var actual = DictationTextBuffer(snapshot: TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0)))!
            actual.accept(echoed)
            self.trackedBuffer = actual
            currentText = echoed
            awaitingInitialKeyboardEcho = false
            DictationDiagnostics.record("target.emptyBaseline.confirmed", Self.describe(observed))
            return true
        }
        return false
    }

    func preparedText(_ text: String) -> String {
        // Never synthesize Return into a terminal. Whisper also normalizes speech whitespace.
        let normalized = text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        return DictationSpacing.prepare(normalized, at: spacingContext,
                                        assumeExistingPrecedingText: assumeExistingPrecedingText)
    }

    private func recordAdoption(expected: TextTargetSnapshot, observed: TextTargetSnapshot) {
        DictationDiagnostics.record("insertion.substitution.adopted", Self.difference(expected: expected, observed: observed))
    }

    private static func difference(expected: TextTargetSnapshot, observed: TextTargetSnapshot) -> [String: String] {
        guard let expected = expected.value, let observed = observed.value else { return [:] }
        return TextSnapshotDifference(expected: expected, observed: observed)?.fields ?? [:]
    }

    private static func describe(_ snapshot: TextTargetSnapshot) -> [String: String] {
        ["valuePresent": String(snapshot.value != nil), "valueUTF16Length": String(snapshot.value?.utf16.count ?? -1),
         "selectionLocation": String(snapshot.selection?.location ?? -1), "selectionLength": String(snapshot.selection?.length ?? -1)]
    }
}

@MainActor
final class NativeTextTarget: DictationTextTarget {
    // Distinguishes our events from the user's typing in the global input monitor.
    static let eventTag: Int64 = 0x4449_4354_4154_45
    private let application: NSRunningApplication
    private let element: AXUIElement?
    private let window: AXUIElement?

    init(application: NSRunningApplication) {
        self.application = application
        let focused = Self.focusedElement()
        element = focused
        window = focused.flatMap { Self.elementAttribute($0, kAXWindowAttribute) }
        if let focused { AXUIElementSetMessagingTimeout(focused, 0.5) }
        var focusedPID: pid_t = 0
        if let focused { AXUIElementGetPid(focused, &focusedPID) }
        let reportedValue = focused.flatMap { Self.attribute($0, kAXValueAttribute) as? String }
        let placeholder = focused.flatMap { Self.attribute($0, "AXPlaceholderValue") as? String }
        DictationDiagnostics.record("target.captured", ["pid": String(application.processIdentifier),
            "focusedPID": String(focusedPID), "role": focused.flatMap { Self.attribute($0, kAXRoleAttribute) as? String } ?? "unavailable",
            "contextReadable": String(hasEditableContext), "insertionMethod": "keyboard",
            "valueMatchesPlaceholder": String(reportedValue != nil && placeholder != nil && reportedValue == placeholder),
            "reportedCharacters": focused.flatMap { Self.attribute($0, kAXNumberOfCharactersAttribute) as? NSNumber }?.stringValue ?? "unavailable"])
    }

    var isFocused: Bool {
        let reason: String?
        if !AXIsProcessTrusted() { reason = "accessibilityNotTrusted" }
        else if IsSecureEventInputEnabled() { reason = "secureInputEnabled" }
        else if application.isTerminated { reason = "targetTerminated" }
        else if NSWorkspace.shared.frontmostApplication?.processIdentifier != application.processIdentifier { reason = "frontmostAppChanged" }
        else if let element {
            if let focused = Self.focusedElement(), CFEqual(element, focused) {
                if let window, let focusedWindow = Self.elementAttribute(focused, kAXWindowAttribute), !CFEqual(window, focusedWindow) {
                    reason = "focusedWindowChanged"
                } else { reason = nil }
            } else { reason = "focusedElementChangedOrUnavailable" }
        } else { reason = nil }
        if let reason {
            DictationDiagnostics.record("focus.check.failed", ["reason": reason,
                "frontmostApp": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unavailable"])
            return false
        }
        return true
    }

    var supportsDirectReplacement: Bool {
        guard let element else { return false }
        var textSettable = DarwinBoolean(false)
        var selectionSettable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &textSettable) == .success
            && AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &selectionSettable) == .success
            && textSettable.boolValue && selectionSettable.boolValue
    }

    private var hasEditableContext: Bool {
        guard let element,
              let role = Self.attribute(element, kAXRoleAttribute) as? String,
              [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) else { return false }
        return Self.isSettable(element, kAXValueAttribute) || Self.isSettable(element, kAXSelectedTextAttribute)
    }

    func snapshot() -> TextTargetSnapshot {
        // Read-only surfaces can expose scrollback or document text rather than an edit buffer.
        // Keystrokes still work there; use context only when the control exposes editable text.
        guard hasEditableContext, let element else { return TextTargetSnapshot() }
        let value = Self.attribute(element, kAXValueAttribute) as? String
        var range = CFRange()
        var selection: NSRange?
        if let wrapped = Self.attribute(element, kAXSelectedTextRangeAttribute),
           CFGetTypeID(wrapped) == AXValueGetTypeID(),
           AXValueGetValue(wrapped as! AXValue, .cfRange, &range) {
            selection = NSRange(location: range.location, length: range.length)
        }
        return TextTargetSnapshot(value: value, selection: selection)
    }

    func replace(range: NSRange, with text: String, restoring selection: NSRange) -> DirectTextReplacement {
        guard let element, setSelection(range, on: element) else { return .unsupported }
        let result = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        if result == .success {
            // Leave a collapsed caret at the end, matching normal typing in native and web editors.
            guard setSelection(NSRange(location: range.location + text.utf16.count, length: 0), on: element) else { return .uncertain }
            return .applied
        }
        return setSelection(selection, on: element) ? .unsupported : .uncertain
    }

    func type(_ edit: LiveTextEdit) async -> Bool {
        guard isFocused, let source = CGEventSource(stateID: .privateState) else { return false }
        source.localEventsSuppressionInterval = 0
        var keystrokes: [[CGEvent]] = []
        for _ in 0..<edit.backspaces {
            guard let down = makeKey(source: source, code: 51, down: true),
                  let up = makeKey(source: source, code: 51, down: false) else { return false }
            keystrokes.append([down, up])
        }
        // Keep scalar pairs intact when chunking UTF-16 for Quartz text events.
        var chunks: [[UInt16]] = [[]]
        for scalar in edit.insertion.unicodeScalars {
            let units = Array(String(scalar).utf16)
            if chunks[chunks.count - 1].count + units.count > 20 { chunks.append([]) }
            chunks[chunks.count - 1].append(contentsOf: units)
        }
        for chunk in chunks where !chunk.isEmpty {
            guard let down = makeKey(source: source, code: 0, down: true),
                  let up = makeKey(source: source, code: 0, down: false) else { return false }
            for event in [down, up] {
                chunk.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
            }
            keystrokes.append([down, up])
        }
        // One burst, so the editor applies the whole revision before redrawing. Pacing it
        // (tried in an earlier build) made every delete-and-retype visibly flash.
        // Standard foreground delivery reaches Chromium's editor input handling.
        for keystroke in keystrokes {
            for event in keystroke { event.post(tap: .cgSessionEventTap) }
        }
        return true
    }

    private func makeKey(source: CGEventSource, code: CGKeyCode, down: Bool) -> CGEvent? {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return nil }
        // The push-to-talk Option modifier must never leak into injected characters/backspaces.
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        return event
    }

    private func setSelection(_ range: NSRange, on element: AXUIElement) -> Bool {
        var range = CFRange(location: range.location, length: range.length)
        guard let wrapped = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, wrapped) == .success
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private static func focusedElement() -> AXUIElement? {
        elementAttribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
