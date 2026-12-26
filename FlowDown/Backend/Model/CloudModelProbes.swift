import Combine
import Foundation
import Storage

/// Automatic eligibility comes only from Add/Duplicate in this session, never from a
/// downloaded file, import, foreground event or a missing probe mark.
@MainActor
final class CloudModelProbes {
    enum State {
        case running, finished(CloudModelProbe.Report), failed(CloudModelProbe.Failure), cancelled
    }

    let changes = PassthroughSubject<(CloudModel.ID, State), Never>()
    /// How the last probe of a model ended, until the next one starts or the app quits.
    private(set) var results: [CloudModel.ID: State] = [:]
    private unowned let manager: ModelManager
    private var pending: Set<CloudModel.ID> = []
    private var tasks: [CloudModel.ID: Task<Void, Never>] = [:]
    var makeProbe: (CloudModel) -> CloudModelProbe = { CloudModelProbe(model: $0) }

    init(_ manager: ModelManager) { self.manager = manager }
    func isRunning(_ id: CloudModel.ID) -> Bool { tasks[id] != nil }
    func awaitsSetup(_ id: CloudModel.ID) -> Bool { pending.contains(id) }

    func added(_ id: CloudModel.ID) {
        guard manager.cloudModel(identifier: id)?.isProbed == false else { return }
        pending.insert(id)
        edited(id)
    }

    func edited(_ id: CloudModel.ID) {
        guard pending.contains(id), let model = manager.cloudModel(identifier: id), !model.isProbed,
              !model.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !model.model_identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              CloudModelSecretSanitizer.normalizedEndpointOrigin(of: model.endpoint) != nil,
              !manager.isMissingSecret(forCloudModel: id) else { return }
        start(id)
    }

    func cancel(_ id: CloudModel.ID) {
        pending.remove(id)
        results[id] = nil
        if let previous = tasks.removeValue(forKey: id) {
            previous.cancel()
            changes.send((id, .cancelled))
        }
    }

    func start(_ id: CloudModel.ID) {
        guard let model = manager.cloudModel(identifier: id),
              !model.model_identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !manager.isMissingSecret(forCloudModel: id), let area = manager.dataAreaForCloudModels, !area.access.isReadOnly else {
            finish(id, .failed(.unavailable))
            return
        }
        guard CloudModelSecretSanitizer.normalizedEndpointOrigin(of: model.endpoint) != nil else {
            finish(id, .failed(.invalidAddress))
            return
        }
        let automatic = pending.contains(id)
        cancel(id)
        tasks[id] = Task {
            let result: State
            do {
                var probe = makeProbe(model)
                if automatic { probe.selectedDetails = ServerModelDetails.remembered(for: model)[model.model_identifier] }
                let report = try await probe.run()
                try Task.checkCancellation()
                guard manager.dataAreaForCloudModels === area, !area.access.isReadOnly,
                      manager.cloudModel(identifier: id)?.hasSameSettings(as: model) == true, !manager.isMissingSecret(forCloudModel: id) else { throw CloudModelProbe.Failure.changed }
                manager.editCloudModel(identifier: id) { report.apply(to: $0) }
                await manager.waitForPendingCloudModelWrites()
                guard let saved = manager.cloudModel(identifier: id), saved.probe == report.mark,
                      saved.endpoint == report.endpoint, saved.response_format == report.format,
                      saved.model_identifier == model.model_identifier,
                      saved.context == (report.context ?? model.context),
                      report.capabilities.allSatisfy({ saved.capabilities.contains($0.key) == $0.value }) else { throw CloudModelProbe.Failure.save }
                result = .finished(report)
            } catch let failure as CloudModelProbe.Failure {
                result = .failed(failure)
            } catch {
                result = .failed((error as? URLError)?.code == .timedOut ? .timeout : .network)
            }
            guard !Task.isCancelled else { return }
            tasks[id] = nil
            finish(id, result)
        }
        changes.send((id, .running))
    }

    private func finish(_ id: CloudModel.ID, _ result: State) {
        results[id] = result
        changes.send((id, result))
    }
}

private extension CloudModel {
    /// The file keeps whole seconds, so reading it back changes the dates without an edit.
    func hasSameSettings(as other: CloudModel) -> Bool {
        let copy = clone()
        copy.assign(\.creation, to: other.creation)
        copy.markModified(other.modified)
        return copy == other
    }
}
