import Foundation

let shapes: [Shape] = [Circle(radius: 1.5), Square(side: 2)]
let tally = Tally()
for shape in shapes {
    tally.add(shape)
}
print(Report(shapes: shapes, total: tally.total()).text)
