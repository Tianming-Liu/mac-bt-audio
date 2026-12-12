/// Each completed acquisition installs its cleanup before the next operation.
final class Lifecycle {
    enum Phase: CaseIterable {
        case stopCapture, stopOutputs, unregister, destroyAggregate, destroyTap, releaseMemory
    }

    private var actions: [Phase: [() throws -> Void]] = [:]

    deinit { _ = close() }

    func onClose(_ phase: Phase, _ action: @escaping () throws -> Void) {
        actions[phase, default: []].append(action)
    }

    func start(_ setup: () throws -> Void) throws {
        do { try setup() }
        catch {
            let issues = close()
            if issues.isEmpty { throw error }
            throw AudioFailure("\(error.localizedDescription)；清理异常：\(issues.joined(separator: "；"))")
        }
    }

    func close() -> [String] {
        var issues: [String] = []
        for phase in Phase.allCases {
            for action in (actions.removeValue(forKey: phase) ?? []).reversed() {
                do { try action() }
                catch { issues.append(error.localizedDescription) }
            }
        }
        return issues
    }
}
