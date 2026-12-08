import SwiftUI

struct CounterView: View {
    let model: CounterModel

    var body: some View {
        Button("Tapped \(model.count) times") {
            model.increment()
        }
        .buttonStyle(.borderedProminent)
    }
}
