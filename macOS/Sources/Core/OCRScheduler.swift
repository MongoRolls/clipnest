import Foundation

package struct OCRScheduler {
    package struct Job: Equatable {
        package let id: String
        package let manual: Bool
        fileprivate let number: Int
    }
    package enum Event { case candidates([String]), automatic(Bool), manual(String), finished(Job, failed: Bool), sleep, wake, stop }
    package enum Action: Equatable { case start(Job), cancelActive, deliver(String), cancelWaiting }

    private var candidates: [String] = [], manualIDs: [String] = [], failures = Set<String>()
    private var active: Job?, cancelling = false, automatic = true, sleeping = false, stopped = false, number = 0
    package init() {}

    package mutating func receive(_ event: Event) -> [Action] {
        var actions: [Action] = []
        switch event {
        case .candidates(let ids): candidates = ids; failures.formIntersection(ids)
        case .automatic(let enabled): automatic = enabled
        case .manual(let id):
            guard !stopped, !sleeping else { return [.cancelWaiting] }
            if !manualIDs.contains(id) { manualIDs.append(id) }
        case let .finished(job, failed):
            guard active == job else { return [] }
            if !cancelling {
                if failed { failures.insert(job.id) } else { failures.remove(job.id) }
                candidates.removeAll { $0 == job.id }
                manualIDs.removeAll { $0 == job.id }
                actions.append(.deliver(job.id))
            }
            (active, cancelling) = (nil, false)
        case .sleep, .stop:
            if case .stop = event { stopped = true } else { sleeping = true }
            manualIDs.removeAll()
            actions.append(.cancelWaiting)
        case .wake: sleeping = false
        }
        if let active {
            if !cancelling && (stopped || sleeping || (!manualIDs.contains(active.id) && (!automatic || !manualIDs.isEmpty))) {
                cancelling = true
                actions.insert(.cancelActive, at: 0)
            }
        } else if !stopped, !sleeping, let id = manualIDs.first ?? (automatic ? candidates.first(where: { !failures.contains($0) }) : nil) {
            number += 1
            let job = Job(id: id, manual: manualIDs.first == id, number: number)
            active = job
            actions.insert(.start(job), at: 0)
        }
        return actions
    }
}
