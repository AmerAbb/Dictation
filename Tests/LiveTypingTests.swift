import AppKit
import Testing
@testable import Dictation

@MainActor
private final class TestTextTarget: DictationTextTarget {
    var isFocused = true
    var supportsDirectReplacement = true
    var ignoreDirectWrites = false
    var leaveCaretUnchanged = false
    var placeholderValue: String?
    var exposesContext = true
    var delayedEchoReads = 0
    /// Mimics NSTextView's "Use smart quotes and dashes", which rewrites typed characters in place.
    var smartQuotes = false
    private var pendingSnapshot: TextTargetSnapshot?
    private var readsRemaining = 0
    var current = TextTargetSnapshot(value: "Before [replace] after", selection: NSRange(location: 7, length: 9))
    var directWrites = 0
    var keyboardWrites = 0
    var lastKeyboardEdit: LiveTextEdit?
    var keyboardEdits: [LiveTextEdit] = []
    /// Mimics Amp dropping or garbling part of a keystroke burst: applied once, after the next write.
    var mangleNextKeyboardWrite: ((inout TextTargetSnapshot) -> Void)?
    /// Mimics an editor that echoes our keys correctly, then rewrites its text from stale state.
    var corruptAfterFirstEcho: ((inout TextTargetSnapshot) -> Void)?
    private var corruptionReadsRemaining = -1
    /// Mimics Amp applying one burst of key events out of order, as session traces showed: the
    /// last backspace lands after the first text event, or two text events trade places.
    var reordersBursts = false
    var snapshotReads = 0

    func flushEcho() {
        if let pendingSnapshot { current = pendingSnapshot }
        pendingSnapshot = nil
        readsRemaining = 0
    }

    func snapshot() -> TextTargetSnapshot {
        snapshotReads += 1
        if corruptionReadsRemaining == 0, let corrupt = corruptAfterFirstEcho {
            corrupt(&current)
            corruptAfterFirstEcho = nil
            corruptionReadsRemaining = -1
        } else if corruptionReadsRemaining > 0 {
            corruptionReadsRemaining -= 1
        }
        if pendingSnapshot != nil {
            if readsRemaining > 0 { readsRemaining -= 1 } else { flushEcho() }
        }
        guard exposesContext else { return TextTargetSnapshot() }
        var snapshot = current
        if current.value == "", let placeholderValue { snapshot.value = placeholderValue }
        return snapshot
    }

    private func substituted(_ text: String) -> String {
        guard smartQuotes else { return text }
        return text.replacingOccurrences(of: "'", with: "\u{2019}").replacingOccurrences(of: "\"", with: "\u{201D}")
    }

    func replace(range: NSRange, with text: String, restoring selection: NSRange) -> DirectTextReplacement {
        directWrites += 1
        let text = substituted(text)
        if !ignoreDirectWrites {
            current.value = (current.value! as NSString).replacingCharacters(in: range, with: text)
            if !leaveCaretUnchanged {
                current.selection = NSRange(location: range.location + text.utf16.count, length: 0)
            }
        }
        return .applied
    }

    func type(_ edit: LiveTextEdit) -> Bool {
        keyboardWrites += 1
        lastKeyboardEdit = edit
        keyboardEdits.append(edit)
        if corruptAfterFirstEcho != nil { corruptionReadsRemaining = 1 }
        let previous = current
        let value = current.value!
        let selection = current.selection!
        var before = String(value.prefix((value as NSString).substring(to: selection.location).count))
        let after = (value as NSString).substring(from: selection.location + selection.length)
        // Key events as NativeTextTarget posts them: backspaces, then text in 20-unit chunks.
        var events: [String?] = Array(repeating: nil, count: edit.backspaces)
        var chunk = ""
        for character in substituted(edit.insertion) {
            if chunk.utf16.count + String(character).utf16.count > 20 { events.append(chunk); chunk = "" }
            chunk.append(character)
        }
        if !chunk.isEmpty { events.append(chunk) }
        if reordersBursts {
            let firstText = edit.backspaces
            if firstText > 0, firstText < events.count { events.swapAt(firstText - 1, firstText) }
            else if firstText == 0, events.count > 1 { events.swapAt(0, 1) }
        }
        for event in events {
            if let text = event { before += text } else { before.removeLast() }
        }
        current.value = before + after
        current.selection = NSRange(location: before.utf16.count, length: 0)
        if let mangle = mangleNextKeyboardWrite {
            mangle(&current)
            mangleNextKeyboardWrite = nil
        }
        if delayedEchoReads > 0 {
            pendingSnapshot = current
            current = previous
            readsRemaining = delayedEchoReads
        }
        return true
    }
}

@Test @MainActor func livePreviewRevisionsAndFinalCorrectionPreserveSurroundingText() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "we sea"))
    #expect(target.current.value == "Before we sea after")
    #expect(await session.update(text: "we see tomorrow"))
    #expect(target.current.value == "Before we see tomorrow after")
    #expect(await session.update(text: "We will see tomorrow."))
    #expect(target.current.value == "Before We will see tomorrow. after")
    let writes = target.directWrites
    #expect(await session.update(text: "We will see tomorrow."))
    #expect(target.directWrites == writes)
}

@Test @MainActor func keyboardFallbackRevisesTextAndReplacesInitialSelection() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello 👩🏽‍💻 cafe\u{301}"))
    #expect(await session.update(text: "Hello 👩🏽‍💻 café!"))
    #expect(target.current.value == "Before Hello 👩🏽‍💻 café! after")
    let writes = target.keyboardWrites
    #expect(await session.update(text: "Hello 👩🏽‍💻 café!"))
    #expect(target.keyboardWrites == writes)
    #expect(target.directWrites == 0)
}

@Test @MainActor func userEditsOrCursorMovesSuspendLiveReplacement() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello"))
    target.current.selection = NSRange(location: 0, length: 0)
    #expect(await session.update(text: "Hello there") == false)
    #expect(target.current.value == "Before Hello after")
    #expect(session.suspendedReason != nil)
}

@Test @MainActor func focusChangesDoNotTypeOrPasteIntoAnotherField() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello"))
    target.isFocused = false
    #expect(await session.update(text: "Hello there") == false)
    #expect(target.current.value == "Before Hello after")
    #expect(target.directWrites == 1)
}

@Test @MainActor func ignoredAccessibilitySuccessDoesNotDuplicateViaKeyboardFallback() async {
    let target = TestTextTarget()
    target.ignoreDirectWrites = true
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello") == false)
    #expect(target.keyboardWrites == 0)
    #expect(target.current.value == "Before [replace] after")
}

@Test func revisionsRespectGraphemesAndUTF16Ranges() {
    let edit = LiveTextEdit.between("Hi 👩🏽‍💻 tomorrow", and: "Hi 👩🏽‍💻 today")
    #expect(edit.backspaces == 6)
    #expect(edit.insertion == "day")
    #expect(edit.prefixUTF16Count == "Hi 👩🏽‍💻 to".utf16.count)
    let accent = LiveTextEdit.between("e\u{301}", and: "a")
    #expect(accent.backspaces == 1)
    #expect(accent.prefixUTF16Count == 0)
    let normalized = LiveTextEdit.between("e\u{301}", and: "é")
    #expect(normalized.backspaces == 1)
    #expect(normalized.insertion == "é")
}

@Test @MainActor func noSpeechRestoresTextReplacedByAProvisionalResult() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Temporary preview"))
    await session.cancel()
    #expect(target.current.value == "Before [replace] after")
}

@Test @MainActor func ignoredAXWriteAllowsFinalPasteOnlyWhileOriginalFieldIsUnchanged() async {
    let target = TestTextTarget()
    target.ignoreDirectWrites = true
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello") == false)
    #expect(session.canPasteFinalText)
    target.isFocused = false
    #expect(!session.canPasteFinalText)
    target.isFocused = true
    target.current.selection = NSRange(location: 0, length: 0)
    #expect(!session.canPasteFinalText)
}

@Test @MainActor func partialAXWriteNeverAllowsAnAdditionalFinalPaste() async {
    let target = TestTextTarget()
    target.leaveCaretUnchanged = true
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello") == false)
    #expect(target.current.value == "Before Hello after")
    #expect(!session.canPasteFinalText)
}

@Test @MainActor func ignoredRevisionAfterSuccessfulInsertionCannotDuplicateTheTranscript() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello"))
    target.ignoreDirectWrites = true
    #expect(await session.update(text: "Hello there") == false)
    #expect(!session.canPasteFinalText)
}

@Test @MainActor func manualInputCancelsAnOtherwiseSafeFinalPasteRetry() async {
    let target = TestTextTarget()
    target.ignoreDirectWrites = true
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello") == false)
    #expect(session.canPasteFinalText)
    session.suspend("User typed or moved the cursor")
    #expect(!session.canPasteFinalText)
}

@Test @MainActor func emptyEditorPlaceholderDoesNotStopInsertionAfterTheFirstWord() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    target.placeholderValue = "Message"
    target.current = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello"))
    #expect(await session.update(text: "Hello there"))
    #expect(await session.update(text: "Hello there!"))
    #expect(target.current.value == "Hello there!")
    #expect(session.suspendedReason == nil)
}

@Test @MainActor func actualExistingTextMatchingAPlaceholderIsStillPreserved() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    target.placeholderValue = "Message"
    target.current = TextTargetSnapshot(value: "Message", selection: NSRange(location: 0, length: 0))
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Hello"))
    #expect(await session.update(text: "Hello there"))
    #expect(target.current.value == "Hello thereMessage")
}

@Test @MainActor func consecutiveDictationsAddOnlyOneBoundarySpaceAcrossPreviewAndFinalEdits() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    let firstSentence = "First sentence."
    target.current = TextTargetSnapshot(value: firstSentence, selection: NSRange(location: firstSentence.utf16.count, length: 0))
    let second = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await second.update(text: "Second"))
    #expect(await second.update(text: "Second sentence."))
    #expect(await second.update(text: "Second sentence."))
    #expect(target.current.value == "First sentence. Second sentence.")
    second.end()
    let third = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await third.update(text: "Third sentence."))
    #expect(target.current.value == "First sentence. Second sentence. Third sentence.")
}

@Test func boundarySpacingRespectsWhitespaceAndPunctuation() {
    let cases: [(String, String, String)] = [
        ("Hello", "world", " world"),
        ("Hello.", "Next sentence.", " Next sentence."),
        ("Hello ", "world", "world"),
        ("Hello\n", "world", "world"),
        ("Hello", ", world", ", world"),
        ("(", "hello", "hello"),
        ("path/", "folder", "folder"),
        ("He said \"", "hello", "hello"),
        ("He said \"hello.\"", "Next sentence.", " Next sentence."),
        ("👋", "Hello", " Hello"),
        ("", "Hello", "Hello"),
        ("Hello.", "", "")
    ]
    for (existing, spoken, expected) in cases {
        let initial = TextTargetSnapshot(value: existing, selection: NSRange(location: existing.utf16.count, length: 0))
        #expect(DictationSpacing.prepare(spoken, at: initial) == expected)
    }
}

@Test func selectedTextAndMidWordDictationDoNotGetAnExtraSpace() {
    let selection = TextTargetSnapshot(value: "Hello world", selection: NSRange(location: 6, length: 5))
    #expect(DictationSpacing.prepare("there", at: selection) == "there")
    let midWord = TextTargetSnapshot(value: "Hello", selection: NSRange(location: 2, length: 0))
    #expect(DictationSpacing.prepare("y", at: midWord) == "y")
    #expect(DictationSpacing.prepare("Hello", at: TextTargetSnapshot()) == "Hello")
}

@Test func continuationHintAddsASpaceOnlyWhenTextContextIsUnavailable() {
    #expect(DictationSpacing.prepare("Next", at: TextTargetSnapshot(), assumeExistingPrecedingText: true) == " Next")
    #expect(DictationSpacing.prepare(", next", at: TextTargetSnapshot(), assumeExistingPrecedingText: true) == ", next")
    let empty = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    #expect(DictationSpacing.prepare("First", at: empty, assumeExistingPrecedingText: true) == "First")
    let selected = TextTargetSnapshot(value: "Existing text", selection: NSRange(location: 0, length: 8))
    #expect(DictationSpacing.prepare("Replacement", at: selected, assumeExistingPrecedingText: true) == "Replacement")
}

@Test @MainActor func noSpeechRemovesTheAutomaticSeparatorAlongWithThePreview() async {
    let target = TestTextTarget()
    let existing = "First sentence."
    target.current = TextTargetSnapshot(value: existing, selection: NSRange(location: existing.utf16.count, length: 0))
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Temporary preview"))
    #expect(target.current.value == "First sentence. Temporary preview")
    await session.cancel()
    #expect(target.current.value == existing)
}

@Test @MainActor func finalPasteFallbackUsesTheSameBoundarySpacing() async {
    let target = TestTextTarget()
    let existing = "First sentence."
    target.current = TextTargetSnapshot(value: existing, selection: NSRange(location: existing.utf16.count, length: 0))
    target.ignoreDirectWrites = true
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "Next sentence.") == false)
    #expect(session.canPasteFinalText)
    #expect(session.preparedText("Next sentence.") == " Next sentence.")
}

@Test @MainActor func defaultLiveInputUsesKeysEvenWhenAXAdvertisesIgnoredSetters() async {
    let target = TestTextTarget()
    target.ignoreDirectWrites = true
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "Hello"))
    #expect(await session.update(text: "Hello there"))
    #expect(target.current.value == "Before Hello there after")
    #expect(target.directWrites == 0)
    #expect(target.keyboardWrites == 2)
}

@Test @MainActor func unchangedFinalTranscriptDoesNotRequeryTheEditor() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "Hello"))
    let readsAfterPreview = target.snapshotReads
    #expect(await session.update(text: "Hello"))
    #expect(target.snapshotReads == readsAfterPreview)
    #expect(target.keyboardWrites == 1)
}

@Test @MainActor func slowEditorEchoDoesNotSuspendLiveInput() async {
    let target = TestTextTarget()
    target.delayedEchoReads = 2
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "Hello"))
    #expect(await session.update(text: "Hello there"))
    #expect(target.current.value == "Before Hello there after")
    #expect(session.suspendedReason == nil)
}

@Test @MainActor func liveKeysWorkWithoutReadableOrWritableAccessibilityText() async {
    let target = TestTextTarget()
    target.exposesContext = false
    target.supportsDirectReplacement = false
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "Hello"))
    #expect(await session.update(text: "Hello there"))
    #expect(target.current.value == "Before Hello there after")
    #expect(target.directWrites == 0)
}

@Test @MainActor func releasingDuringEchoWaitPreservesOwnershipForTheFinalPass() async {
    let target = TestTextTarget()
    target.delayedEchoReads = 4
    let session = LiveTypingSession(target: target)
    let preview = Task { await session.update(text: "Hello") }
    while target.keyboardWrites == 0 { await Task.yield() }
    preview.cancel()
    _ = await preview.value
    #expect(session.suspendedReason == nil)
    target.flushEcho()
    target.delayedEchoReads = 0
    #expect(await session.update(text: "Hello there"))
    #expect(target.current.value == "Before Hello there after")
}

// A mouse click raised NSInternalInconsistencyException here, which AppKit swallowed
// mid-drain and left every MainActor task (release detection, Cancel cleanup) stalled.
@Test func inputMonitorClassifiesMouseEventsWithoutReadingKeyCode() throws {
    let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    #expect(!LiveTypingSession.isDictationShortcutKey(click))

    let backtick = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
        timestamp: 0, windowNumber: 0, context: nil, characters: "`", charactersIgnoringModifiers: "`",
        isARepeat: false, keyCode: 50))
    #expect(LiveTypingSession.isDictationShortcutKey(backtick))
}

// Smart quotes rewrite ' as ’ in place: same length, same caret, different text. That used to
// look like a user edit, stopping live typing mid-sentence and dumping the rest to the clipboard.
@Test @MainActor func editorSmartQuotesDoNotSuspendLiveTyping() async {
    let target = TestTextTarget()
    target.smartQuotes = true
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "it's"))
    #expect(await session.update(text: "it's not \"done\""))
    #expect(await session.update(text: "It's not \"done\" yet"))
    #expect(target.current.value == "Before It\u{2019}s not \u{201D}done\u{201D} yet after")
    #expect(session.suspendedReason == nil)
}

@Test @MainActor func smartQuotedTextIsNotRetypedOnLaterRevisions() async {
    let target = TestTextTarget()
    target.smartQuotes = true
    target.supportsDirectReplacement = false
    target.current = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "don't stop"))
    let writes = target.keyboardWrites
    #expect(await session.update(text: "don't stop now"))
    #expect(target.current.value == "don\u{2019}t stop now")
    // The final pass agrees with the field apart from the editor's own quote style.
    #expect(await session.update(text: "don't stop now"))
    #expect(target.keyboardWrites == writes + 1)
}

@Test @MainActor func smartQuotesDuringDirectReplacementAreAccepted() async {
    let target = TestTextTarget()
    target.smartQuotes = true
    let session = LiveTypingSession(target: target, preferKeyboard: false)
    #expect(await session.update(text: "we're here"))
    #expect(await session.update(text: "we're here now"))
    #expect(target.current.value == "Before we\u{2019}re here now after")
    #expect(session.suspendedReason == nil)
}

@Test @MainActor func realEditsInsideTheDictatedRangeStillSuspend() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "Hello"))
    target.current.value = "Before Jello after"
    #expect(await session.update(text: "Hello there") == false)
    #expect(session.suspendedReason != nil)
}

@Test @MainActor func editsOutsideTheDictatedRangeStillSuspendEvenWithSmartQuotes() async {
    let target = TestTextTarget()
    target.smartQuotes = true
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "it's"))
    target.current.value = "Before it\u{2019}s after!"
    #expect(await session.update(text: "it's here") == false)
    #expect(session.suspendedReason != nil)
}

@Test func typographicFoldingTreatsSmartAndStraightQuotesAsEqual() {
    let edit = LiveTextEdit.between("it\u{2019}s \u{201C}ok\u{201D}", and: "it's \"ok\" now")
    #expect(edit.backspaces == 0)
    #expect(edit.insertion == " now")
    #expect(edit.applied(to: "it\u{2019}s \u{201C}ok\u{201D}") == "it\u{2019}s \u{201C}ok\u{201D} now")
    #expect(LiveTextEdit.between("can't", and: "cant").backspaces == 2)
}

@Test func snapshotMismatchDiagnosticsNameOnlyTheDifferingCharacterClass() {
    let quote = TextSnapshotDifference(expected: "Before it's", observed: "Before it\u{2019}s")
    #expect(quote?.utf16Offset == 9)
    #expect(quote?.expected == "U+0027")
    #expect(quote?.observed == "U+2019")
    let letters = TextSnapshotDifference(expected: "Hello", observed: "Jello")
    #expect(letters?.expected == "letter")
    #expect(letters?.observed == "letter")
    #expect(TextSnapshotDifference(expected: "same", observed: "same") == nil)
    let truncated = TextSnapshotDifference(expected: "abc", observed: "ab")
    #expect(truncated?.observed == "end")
}

// Whisper re-decodes the whole utterance on every preview and restyles words it already gave
// ("maybe" → "Maybe,"). Retyping those meant 100+ backspaces in a burst, which Amp mangled.
@Test func liveRevisionsKeepEarlierWordsThatOnlyChangedCaseOrPunctuation() {
    let current = " maybe the top hundred songs currently or"
    let next = " Maybe, the top 100 songs, currently or historically"
    // "hundred" → "100" is a real change, so typing resumes from there.
    #expect(LiveRevision.stabilized(current: current, next: next) == " maybe the top 100 songs, currently or historically")
    let cosmetic = LiveRevision.stabilized(current: " we could do a game where users get",
                                           next: " We could do a game, where users get a song")
    #expect(cosmetic == " we could do a game where users get a song")
}

@Test func liveRevisionsStillRestyleTheLastFewWords() {
    #expect(LiveRevision.stabilized(current: " one two three four five", next: " one two three Four five.") == " one two three Four five.")
    #expect(LiveRevision.stabilized(current: " we need hist", next: " we need historically") == " we need historically")
    #expect(LiveRevision.stabilized(current: "", next: "Hello") == "Hello")
    #expect(LiveRevision.stabilized(current: " a b c d e f", next: " x b c d e f") == " x b c d e f")
}

@Test @MainActor func liveUpdatesDoNotRetypeEarlierRestyledWordsButTheFinalPassDoes() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    target.current = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "maybe the top hundred songs currently", live: true))
    #expect(await session.update(text: "Maybe, the top hundred songs currently or historically", live: true))
    #expect(target.lastKeyboardEdit?.backspaces == 0)
    #expect(target.current.value == "maybe the top hundred songs currently or historically")
    #expect(await session.update(text: "Maybe, the top hundred songs currently or historically."))
    #expect(target.current.value == "Maybe, the top hundred songs currently or historically.")
}

@Test @MainActor func anEditorThatRewritesItsTextAfterEchoingSuspendsInsteadOfGarbling() async {
    let target = TestTextTarget()
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "songs"))
    target.corruptAfterFirstEcho = { $0.value = "Before songsholic currently or his after" }
    #expect(await session.update(text: "songs currently or historically") == false)
    #expect(session.suspendedReason != nil)
    #expect(!session.canPasteFinalText)
}

// Session logs showed Amp mangling a 117-backspace live retype after Whisper revised an early
// word. While speaking, revisions that reach far back wait for the release pass instead.
@Test func liveRevisionsNeverRetypeFarBackWhileSpeaking() {
    let current = " we want to ship the dictation fix today and then look at the overlay next week"
    let next = " We want to fix the dictation bug today and then look at the overlay next week before Friday"
    let stabilized = LiveRevision.stabilized(current: current, next: next)
    #expect(stabilized == current + " before Friday")
    #expect(LiveTextEdit.between(current, and: stabilized).backspaces <= LiveRevision.maxLiveBackspaces)
}

@Test func farBackRevisionsStillReviseTheLastWordsOnceAligned() {
    let current = " we want to ship the dictation fix today and then look at the overlay next weak"
    let next = " We want to fix the dictation bug today and then look at the overlay next week, before Friday"
    #expect(LiveRevision.stabilized(current: current, next: next)
        == " we want to ship the dictation fix today and then look at the overlay next week, before Friday")
}

@Test func farBackRevisionsWithNoSharedEndingWaitForALaterPreview() {
    let current = " we want to ship the dictation fix today and then look at the overlay next week"
    let next = " Totally different words that share nothing with what was typed during this preview"
    #expect(LiveRevision.stabilized(current: current, next: next) == current)
}

// One 159-backspace burst at release left Amp 122 characters short of the transcript.
@Test @MainActor func largeRevisionsAreTypedInSmallConfirmedSteps() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    target.current = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    let session = LiveTypingSession(target: target)
    let body = String(repeating: "alpha beta gamma delta ", count: 8)
    #expect(await session.update(text: "So " + body))
    #expect(await session.update(text: "And " + body + "done."))
    #expect(target.current.value == "And " + body + "done.")
    #expect(target.keyboardEdits.count > 2)
    for edit in target.keyboardEdits {
        #expect(edit.backspaces <= LiveTypingSession.maxBurstBackspaces)
        #expect(edit.insertion.count <= LiveTypingSession.maxBurstCharacters)
    }
}

@MainActor private func mangledSession(directReplacement: Bool) async -> (TestTextTarget, LiveTypingSession) {
    let target = TestTextTarget()
    target.supportsDirectReplacement = directReplacement
    target.current = TextTargetSnapshot(value: "Before  after", selection: NSRange(location: 7, length: 0))
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "Hello there"))
    target.mangleNextKeyboardWrite = {
        $0.value = "Before Hello thxre frend after"
        $0.selection = NSRange(location: "Before Hello thxre frend".utf16.count, length: 0)
    }
    #expect(await session.update(text: "Hello there friend") == false)
    return (target, session)
}

// The field held a damaged copy of the dictation and the full text only reached the clipboard.
@Test @MainActor func releaseRepairsADictationTheEditorMangled() async {
    let (target, session) = await mangledSession(directReplacement: true)
    #expect(session.canRepair)
    #expect(await session.repair(text: "Hello there friend."))
    #expect(target.current.value == "Before Hello there friend. after")
    #expect(session.suspendedReason == nil)
}

@Test @MainActor func repairFallsBackToKeysWhenTheCaretIsAtTheDictationEnd() async {
    let (target, session) = await mangledSession(directReplacement: false)
    let writes = target.keyboardWrites
    #expect(await session.repair(text: "Hello there friend."))
    #expect(target.current.value == "Before Hello there friend. after")
    #expect(target.keyboardWrites > writes)
}

@Test @MainActor func repairDoesNotTypeWhenTheCaretIsElsewhere() async {
    let (target, session) = await mangledSession(directReplacement: false)
    target.current.selection = NSRange(location: 2, length: 0)
    #expect(await session.repair(text: "Hello there friend.") == false)
    #expect(target.current.value == "Before Hello thxre frend after")
}

@Test @MainActor func repairNeverOverwritesAfterTheUserTypedOrClicked() async {
    let (target, session) = await mangledSession(directReplacement: true)
    session.suspend("Typing or cursor movement interrupted live insertion", byUser: true)
    #expect(!session.canRepair)
    #expect(await session.repair(text: "Hello there friend.") == false)
    #expect(target.current.value == "Before Hello thxre frend after")
}

@Test @MainActor func repairRefusesWhenTextOutsideTheDictationChanged() async {
    let (target, session) = await mangledSession(directReplacement: true)
    target.current.value = "Bxfore Hello thxre frend after"
    #expect(await session.repair(text: "Hello there friend.") == false)
    #expect(target.current.value == "Bxfore Hello thxre frend after")
}

// Amp applied a revision's last backspace after the text typed behind it: Whisper turning
// "today. So" into "today so we…" left "today. so w…", and live typing stopped mid-sentence.
@Test @MainActor func revisionsFinishDeletingBeforeTheirReplacementIsTyped() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    target.current = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    target.reordersBursts = true
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "It ships today. So", live: true))
    #expect(await session.update(text: "It ships today so we can test it", live: true))
    #expect(target.current.value == "It ships today so we can test it")
    #expect(session.suspendedReason == nil)
    for edit in target.keyboardEdits {
        #expect(edit.backspaces == 0 || edit.insertion.isEmpty)
    }
}

// Amp also swapped the two text events of a 21-character insertion, putting its final "." first.
@Test @MainActor func eachStepTypesAtMostOneTextEvent() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    target.current = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    target.reordersBursts = true
    let session = LiveTypingSession(target: target)
    let sentence = "This sentence is clearly longer than one key event can carry."
    #expect(await session.update(text: sentence, live: true))
    #expect(target.current.value == sentence)
    #expect(session.suspendedReason == nil)
}

// The release repair retyped the same mixed burst and Amp damaged it at the same place again.
@Test @MainActor func releaseRepairByKeysSurvivesAnEditorThatReordersBursts() async {
    let (target, session) = await mangledSession(directReplacement: false)
    target.reordersBursts = true
    #expect(await session.repair(text: "Hello there friend."))
    #expect(target.current.value == "Before Hello there friend. after")
}

// Some editors report their placeholder as the value of an empty field, so a revision that
// deletes the whole dictation cannot be confirmed by reading it back.
@Test @MainActor func revisingTheFirstWordInAPlaceholderFieldDoesNotSuspend() async {
    let target = TestTextTarget()
    target.supportsDirectReplacement = false
    target.placeholderValue = "Message"
    target.current = TextTargetSnapshot(value: "", selection: NSRange(location: 0, length: 0))
    let session = LiveTypingSession(target: target)
    #expect(await session.update(text: "I", live: true))
    #expect(await session.update(text: "Hi there", live: true))
    #expect(target.current.value == "Hi there")
    #expect(session.suspendedReason == nil)
}
