import ConfigurableKit
@testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@MainActor
@Suite(.serialized, .globalAppState)
struct DefaultPromptTextTests {
    typealias PromptType = ModelManager.PromptType

    /// Selects `prompt` and puts the selection and every text back afterwards.
    private func with(_ prompt: PromptType, _ body: () async throws -> Void) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let before = (manager.defaultPrompt, manager.additionalPrompt, PromptType.minimal.text, PromptType.complete.text)
        defer { (manager.defaultPrompt, manager.additionalPrompt, PromptType.minimal.text, PromptType.complete.text) = before }
        (manager.defaultPrompt, manager.additionalPrompt) = (prompt, "")
        PromptType.allCases.forEach { $0.text = $0.builtInText }
        try await body()
    }

    @Test
    func `an edited text is used wherever the default prompt is built, with its placeholders filled in`() async throws {
        try await with(.minimal) {
            #expect(PromptType.none.text.isEmpty && PromptType.minimal.text == PromptType.minimal.builtInText)
            PromptType.minimal.text = "Edited {{Template.systemLanguage}} {{Template.appLanguage}}"
            let expected = "Edited \(Locale.current.identifier) \(Bundle.main.preferredLocalizations.first ?? "en")"

            #expect(PromptType.minimal.createPrompt() == expected)
            #expect(InferenceIntentHandler.preparePrompt() == expected)
            #expect(PromptType.complete.text == PromptType.complete.builtInText, "each prompt has its own text")
        }
    }

    @Test
    func `resetting removes the stored text, so that later built-in texts are followed`() async throws {
        try await with(.complete) {
            let key = "Model.Inference.Prompt.Default.Text.complete"
            PromptType.complete.text = "Edited"
            #expect(ConfigurableKit.storage.value(forKey: key) != nil)
            PromptType.complete.text = PromptType.complete.builtInText
            #expect(ConfigurableKit.storage.value(forKey: key) == nil)
        }
    }

    @Test
    func `the editor shows, resets and saves the text of the selected prompt`() async throws {
        try await with(.complete) {
            PromptType.complete.text = "Edited"
            let editor = DefaultPromptTextController(prompt: .complete)
            let navigation = UINavigationController(rootViewController: UIViewController())
            navigation.pushViewController(editor, animated: false)
            editor.loadViewIfNeeded()
            editor.viewWillAppear(false)
            #expect(editor.textView.text == "Edited")

            let reset = try #require(editor.navigationItem.rightBarButtonItems?.last)
            #expect(reset.title == String(localized: "Reset"))
            reset.primaryAction?.performWithSender(nil, target: nil)
            #expect(editor.textView.text == PromptType.complete.builtInText && PromptType.complete.text == "Edited")
            editor.done()
            #expect(PromptType.complete.text == PromptType.complete.builtInText)
        }
    }

    @Test
    func `the row is disabled only while None is selected`() async throws {
        for prompt in PromptType.allCases {
            try await with(prompt) {
                let key = ModelManager.defaultPromptConfigurableObject.key
                let stored = ConfigurableKit.storage.value(forKey: key)
                defer { ConfigurableKit.storage.setValue(stored, forKey: key) }
                ConfigurableKit.set(value: prompt.rawValue, forKey: key)
                let row = ModelManager.defaultPromptTextConfigurableObject.createView()
                try await Task.sleep(for: .milliseconds(100))
                #expect(row.isUserInteractionEnabled == (prompt != .none))
            }
        }
    }
}
