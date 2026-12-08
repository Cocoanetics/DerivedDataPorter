import SwiftUI
import Greeter

struct ContentView: View {
    @State private var model = CounterModel()

    var body: some View {
        VStack(spacing: 16) {
            Text(Greeter.greeting(for: "World"))
                .font(.title)
            CounterView(model: model)
        }
        .padding()
    }
}

#Preview {
    ContentView()
}
