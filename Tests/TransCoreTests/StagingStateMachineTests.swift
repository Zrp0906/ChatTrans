import Testing
@testable import TransCore

@Suite("Staging State Machine Tests")
struct StagingStateMachineTests {
    @Test("Two-step confirm flow translates first, then commits on second confirm")
    func twoStepConfirmHappyPath() {
        var sm = StagingStateMachine()

        // Empty confirm does nothing
        #expect(sm.handleConfirm() == .none)

        // User types Chinese
        sm.updateInputText("明天晚上一起吃饭吗")
        #expect(sm.phase == .editing)

        // Step 1 confirm -> requests translation
        #expect(sm.handleConfirm() == .requestTranslation("明天晚上一起吃饭吗"))
        #expect(sm.isTranslating == true)

        // Premature second press while translating is ignored safely
        #expect(sm.handleConfirm() == .none)

        // DeepL returns translation
        let output = TranslationOutput(
            sourceText: "明天晚上一起吃饭吗",
            translatedText: "Want to have dinner together tomorrow night?",
            fromCache: false,
            latencyMs: 140
        )
        sm.handleTranslationSuccess(output, for: "明天晚上一起吃饭吗")
        #expect(sm.previewOutput == output)

        // Step 2 confirm -> commits translated English and resets
        #expect(
            sm.handleConfirm(forceAutoSend: false) ==
            .commit(text: "Want to have dinner together tomorrow night?", forceAutoSend: false)
        )
        #expect(sm.inputText == "")
        #expect(sm.phase == .editing)
    }

    @Test("Editing text while previewing drops back to editing phase for re-translation")
    func editingDuringPreviewDropsBackToEditing() {
        var sm = StagingStateMachine()
        sm.updateInputText("你好")
        _ = sm.handleConfirm()
        sm.handleTranslationSuccess(
            TranslationOutput(sourceText: "你好", translatedText: "Hello"),
            for: "你好"
        )
        #expect(sm.previewOutput != nil)

        sm.updateInputText("你好呀")
        #expect(sm.phase == .editing)
        #expect(sm.previewOutput == nil)

        #expect(sm.handleConfirm() == .requestTranslation("你好呀"))
    }

    @Test("Stale translation response is ignored if user already edited text")
    func staleTranslationResponseIsIgnoredAfterUserEdit() {
        var sm = StagingStateMachine()
        sm.updateInputText("测试")
        _ = sm.handleConfirm()

        sm.updateInputText("测试一下")
        #expect(sm.phase == .editing)

        sm.handleTranslationSuccess(
            TranslationOutput(sourceText: "测试", translatedText: "Test"),
            for: "测试"
        )
        #expect(sm.phase == .editing)
        #expect(sm.previewOutput == nil)
    }

    @Test("Error state allows retrying on next confirm press")
    func errorAllowsRetryOnConfirm() {
        var sm = StagingStateMachine()
        sm.updateInputText("你好")
        _ = sm.handleConfirm()
        sm.handleTranslationFailure("网络超时", for: "你好")
        #expect(sm.errorMessage == "网络超时")

        #expect(sm.handleConfirm() == .requestTranslation("你好"))
        #expect(sm.isTranslating == true)
    }

    @Test("Escape clears input and dismisses staging panel")
    func escapeResetsAndDismisses() {
        var sm = StagingStateMachine()
        sm.updateInputText("谢谢")
        _ = sm.handleConfirm()

        #expect(sm.handleEscape() == .dismiss)
        #expect(sm.inputText == "")
        #expect(sm.phase == .editing)
    }

    @Test("Force auto-send propagates on second confirm")
    func forceAutoSendPropagatesOnSecondConfirm() {
        var sm = StagingStateMachine()
        sm.updateInputText("收到")
        _ = sm.handleConfirm()
        sm.handleTranslationSuccess(
            TranslationOutput(sourceText: "收到", translatedText: "Got it"),
            for: "收到"
        )

        #expect(sm.handleConfirm(forceAutoSend: true) == .commit(text: "Got it", forceAutoSend: true))
    }
}
