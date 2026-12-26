import ConfigurableKit
import Storage
import UIKit

extension CloudModelEditorController {
    func addProbeRow() {
        probeInfoView = addInfoRow(
            icon: "scope", title: "Probe",
            description: "Asks the server for the format, context length and capabilities of this model, and sets them here.",
            value: probeDisplayValue,
            menu: { [weak self] _ in self?.buildProbeMenu() ?? [] },
        )
    }

    func observeProbe() {
        ModelManager.shared.probes.changes
            .sink { [weak self] id, state in if let self, id == identifier { probeDidChange(to: state) } }
            .store(in: &cancellables)
        // A new address or identifier takes the mark away.
        ModelManager.shared.cloudModels
            .ensureMainThread()
            .sink { [weak self] _ in self?.refreshProbeRow() }
            .store(in: &cancellables)
    }

    private var probeFailure: CloudModelProbe.Failure? {
        if case let .failed(failure) = ModelManager.shared.probes.results[identifier] { failure } else { nil }
    }

    private var probeDisplayValue: String {
        if ModelManager.shared.probes.isRunning(identifier) { return String(localized: "Probing…") }
        if probeFailure != nil { return String(localized: "Failed") }
        let isProbed = ModelManager.shared.cloudModel(identifier: identifier)?.isProbed ?? false
        return isProbed ? String(localized: "Probed") : String(localized: "Not Probed")
    }

    private func refreshProbeRow() { probeInfoView?.configure(value: probeDisplayValue) }

    private func buildProbeMenu() -> [UIMenuElement] {
        let probes = ModelManager.shared.probes
        if probes.isRunning(identifier) {
            return [menuAction("Stop Probing", icon: "stop.circle") { [identifier] in probes.cancel(identifier) }]
        }
        let start: @MainActor () -> Void = { [weak self] in
            guard let self, !presentAddressQuestion() else { return }
            presentsProbeResult = true
            probes.start(identifier)
        }
        if let probeFailure {
            return [UIMenu(title: probeFailure.explanation, options: .displayInline, children: [menuAction("Try Again", icon: "arrow.clockwise", handler: start)])]
        }
        guard ModelManager.shared.cloudModel(identifier: identifier)?.isProbed == true else {
            return [menuAction("Probe Now", icon: "scope", handler: start)]
        }
        let again = UIMenu(
            title: String(localized: "Probing again replaces what you changed by hand."), options: .displayInline,
            children: [menuAction("Probe Again", icon: "arrow.clockwise", handler: start)],
        )
        guard case let .finished(report) = probes.results[identifier] else { return [again] }
        return [menuAction("Show Result", icon: "list.bullet") { [weak self] in
            self?.presentSettingAlert(title: "Probe Finished", message: "\(report.summary)")
        }, again]
    }

    private func probeDidChange(to state: CloudModelProbes.State) {
        switch state {
        case .running: break
        case .cancelled: presentsProbeResult = false
        case let .finished(report):
            responseFormatInfoView?.configure(value: report.format.localizedTitle)
            endpointInfoView?.configure(value: report.endpoint)
            refreshModelDetailRows()
            presentProbeResult(title: "Probe Finished", message: report.summary)
        case let .failed(failure):
            presentProbeResult(title: "Probe Failed", message: failure.explanation)
        }
        refreshProbeRow()
    }

    /// Only for a probe started by hand. One that starts by itself must not interrupt the setup.
    private func presentProbeResult(title: String.LocalizationValue, message: String) {
        guard presentsProbeResult else { return }
        presentsProbeResult = false
        (presentedViewController ?? self).presentSettingAlert(title: title, message: "\(message)")
    }
}

private extension CloudModelProbe.Report {
    var summary: String {
        let unknown = String(localized: "Unknown, Not Changed")
        let rows = [
            (String(localized: "Content Format"), format.localizedTitle),
            (String(localized: "Context Length"), context?.title ?? unknown),
        ] + ModelCapabilities.allCases.map { capability in
            (String(localized: capability.title), capabilities[capability].map { $0 ? String(localized: "On") : String(localized: "Off") } ?? unknown)
        }
        return rows.map { "\($0): \($1)" }.joined(separator: "\n")
    }
}

private extension CloudModelProbe.Failure {
    var explanation: String {
        switch self {
        case .invalidAddress: String(localized: "The inference endpoint is not a valid address.")
        case .unavailable: String(localized: "Fill in the model identifier and the authorization token first.")
        case .authentication: String(localized: "The server did not accept the authorization token.")
        case .quota: String(localized: "The server reports a rate limit or a lack of credit.")
        case .timeout: String(localized: "The server did not answer in time.")
        case .network: String(localized: "The server could not be reached.")
        case let .server(status): String(localized: "The server answered with error \(status).")
        case .unknownFormat: String(localized: "The server answered in none of the known formats. Check the inference endpoint and the model identifier.")
        case .changed: String(localized: "The model was edited during the probe. Please try again.")
        case .save: String(localized: "The result could not be saved.")
        }
    }
}
