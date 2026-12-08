import Observation

@Observable
@MainActor
final class CounterModel {
    private(set) var count = 0

    func increment() {
        count += 1
    }
}
