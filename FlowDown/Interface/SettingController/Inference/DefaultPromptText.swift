import Combine
import ConfigurableKit
import UIKit

extension ModelManager.PromptType {
    private var textKey: String { "Model.Inference.Prompt.Default.Text.\(rawValue)" }

    /// The user's text, or the built-in one. Only a text that differs is stored, so an unedited prompt follows app updates.
    var text: String {
        get { ConfigurableKit.value(forKey: textKey) ?? builtInText }
        nonmutating set {
            if newValue == builtInText { ConfigurableKit.storage.setValue(nil, forKey: textKey) } else { ConfigurableKit.set(value: newValue, forKey: textKey) }
        }
    }
}

extension ModelManager {
    static let defaultPromptTextConfigurableObject = ConfigurableObject(
        icon: "text.alignleft",
        title: "Default Prompt Text",
        explain: "View or edit the text of the selected default prompt. Placeholders in double braces are filled in when a conversation is created.",
        ephemeralAnnotation: DefaultPromptTextAnnotation(),
    )
}

private final class DefaultPromptTextAnnotation: TextEditorAnnotation {
    init() {
        super.init { view in
            view.parentViewController?.navigationController?.pushViewController(DefaultPromptTextController(prompt: ModelManager.shared.defaultPrompt), animated: true)
        }
    }

    /// "None" has no text, so the row is disabled while it is selected.
    override func createView(fromObject object: ConfigurableObject) -> ConfigurableView {
        let view = super.createView(fromObject: object)
        let hasText = ConfigurableKit.publisher(forKey: ModelManager.defaultPromptConfigurableObject.key, type: String.self)
            .map { $0 != ModelManager.PromptType.none.rawValue }
            .eraseToAnyPublisher()
        view.subscribeToAvailability(hasText, initialValue: ModelManager.shared.defaultPrompt != .none)
        return view
    }
}

/// The text editor with a button that puts the built-in text back. Like any other edit, it counts after Done.
final class DefaultPromptTextController: TextEditorContentController {
    private let prompt: ModelManager.PromptType

    init(prompt: ModelManager.PromptType) {
        self.prompt = prompt
        super.init()
        title = String(localized: "Default Prompt")
        text = prompt.text
        callback = { prompt.text = $0 }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItems?.append(UIBarButtonItem.duoItem(
            title: String(localized: "Reset"),
            symbol: "arrow.counterclockwise",
            priority: .low,
            primaryAction: UIAction { [weak self] _ in if let self { textView.text = prompt.builtInText } },
        ))
    }
}
