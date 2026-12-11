import Foundation

/// Pure state machine governing the 2-step staging bar flow:
/// `editing` --(confirm 1)--> `translating` --(API ok)--> `preview` --(confirm 2)--> `commit`
public struct StagingStateMachine: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case editing
        case translating(sourceText: String)
        case preview(TranslationOutput)
        case error(sourceText: String, message: String)
    }

    public enum Effect: Equatable, Sendable {
        case none
        case requestTranslation(String)
        case commit(text: String, forceAutoSend: Bool)
        case dismiss
    }

    public private(set) var inputText: String = ""
    public private(set) var phase: Phase = .editing

    public init() {}

    public var isTranslating: Bool {
        if case .translating = phase { return true }
        return false
    }

    public var previewOutput: TranslationOutput? {
        if case .preview(let output) = phase { return output }
        return nil
    }

    public var errorMessage: String? {
        if case .error(_, let msg) = phase { return msg }
        return nil
    }

    public mutating func reset() {
        inputText = ""
        phase = .editing
    }

    /// Drops an existing preview/error back to `.editing` without clearing `inputText` (e.g. when switching engines).
    public mutating func invalidatePreviewForRetranslate() {
        phase = .editing
    }

    /// Called whenever the user types, deletes, or pastes text inside the staging text box.
    /// Automatically drops back to `.editing` if the user modifies text after seeing a preview or error.
    @discardableResult
    public mutating func updateInputText(_ newText: String) -> Effect {
        guard newText != inputText else { return .none }
        inputText = newText
        phase = .editing
        return .none
    }

    /// Triggered when the user presses their configured confirm key (e.g. Enter / Tab / Space / Cmd+Enter).
    /// `forceAutoSend`: true when the user explicitly used Cmd+Enter on preview to send immediately.
    @discardableResult
    public mutating func handleConfirm(forceAutoSend: Bool = false) -> Effect {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)

        switch phase {
        case .editing, .error:
            guard !trimmed.isEmpty else { return .none }
            phase = .translating(sourceText: trimmed)
            return .requestTranslation(trimmed)

        case .translating:
            // Ignore premature second press while DeepL is still in flight so user always sees the preview first.
            return .none

        case .preview(let output):
            guard !output.translatedText.isEmpty else { return .none }
            reset()
            return .commit(text: output.translatedText, forceAutoSend: forceAutoSend)
        }
    }

    /// Called when an async translation completes. Ignores stale responses if user already edited text.
    public mutating func handleTranslationSuccess(_ output: TranslationOutput, for sourceText: String) {
        guard case .translating(let expected) = phase, expected == sourceText else {
            return
        }
        phase = .preview(output)
    }

    /// Called when an async translation fails. Ignores stale failures if user already edited text.
    public mutating func handleTranslationFailure(_ message: String, for sourceText: String) {
        guard case .translating(let expected) = phase, expected == sourceText else {
            return
        }
        phase = .error(sourceText: sourceText, message: message)
    }

    @discardableResult
    public mutating func handleEscape() -> Effect {
        reset()
        return .dismiss
    }
}
