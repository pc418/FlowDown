import Storage
import UIKit

extension ModelContextLength {
    /// Reads a number that the user typed, or nil when it is not a positive whole number.
    init?(input: String) {
        guard let number = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(rawValue: number)
    }

    /// The entry below the presets that asks for any other number.
    @MainActor
    static func customAction(current: Self?, view: ConfigurableInfoView, onSelect: @escaping (Self) -> Void) -> UIAction {
        let isCustom = current.map { !allCases.contains($0) } ?? false
        return menuAction("Custom…", icon: "number", state: isCustom ? .on : .off) { [weak view] in
            view?.parentViewController?.presentInputAlert(
                title: "Context Length", message: "Enter a whole number of tokens greater than zero.",
                placeholder: "Context Length", text: current.map { String($0.rawValue) } ?? "",
            ) { input in
                guard let length = Self(input: input) else {
                    view?.parentViewController?.presentSettingAlert(title: "Error", message: "Enter a whole number of tokens greater than zero.")
                    return
                }
                onSelect(length)
                view?.configure(value: length.title)
            }
        }
    }
}
