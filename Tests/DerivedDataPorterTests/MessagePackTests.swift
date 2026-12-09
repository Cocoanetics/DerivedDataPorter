import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Swift Build's MessagePack")
struct MessagePackTests {
    private func integers(_ node: PackNode) -> [Int64] {
        node.elements.compactMap { element in
            if case .integer(let value) = element.value { return value }
            return nil
        }
    }

    @Test("Numbers, truth values and nothing are read")
    func scalars() throws {
        let data: [UInt8] =
            Pack.array([
                [0x00], [0x7f], [0xc3], [0xc2], [0xe0, 0xfe], [0xcf] + Pack.length(0x0102_0304_0506_0708, 8),
                [0xd3] + [UInt8](repeating: 0xff, count: 8), [0xc0], [0xca, 1, 2, 3, 4],
                [0xcb, 1, 2, 3, 4, 5, 6, 7, 8],
            ])
        let node = try PackNode.decode(data)
        #expect(node.elements.count == 10)
        #expect(integers(node) == [0, 127, 1, 0, 254, 0x0102_0304_0506_0708, -1])
        #expect(node.elements[7].isNull)
        #expect(!node.elements[0].isNull)
        // A number with a fraction is passed over; nothing asks for one.
        #expect(node.elements[8].bytes == nil && node.elements[8].elements.isEmpty)
        #expect(node.elements[8].range == 26..<31)
        #expect(node.elements[9].range == 31..<40)
        #expect(node.range == 0..<data.count)
    }

    @Test("Text and bytes are read alike, with every width of length")
    func strings() throws {
        let long = [UInt8](repeating: UInt8(ascii: "x"), count: 300)
        let huge = [UInt8](repeating: UInt8(ascii: "y"), count: 70_000)
        let values: [[UInt8]] = [
            Pack.string(""), Pack.string("abc"), Pack.string(String(repeating: "a", count: 31)),
            Pack.string(String(repeating: "b", count: 32)), Pack.string("abc", width: 1), Pack.string(long),
            Pack.string("abc", width: 2), Pack.string(huge), Pack.string("abc", width: 4), Pack.binary([0, 1, 2]),
            Pack.binary(long), Pack.binary(huge), Pack.binary([], width: 2),
        ]
        let data = Pack.array(values)
        let node = try PackNode.decode(data)
        #expect(
            node.elements.map { $0.bytes?.count } == [0, 3, 31, 32, 3, 300, 3, 70_000, 3, 3, 300, 70_000, 0])
        #expect(node.elements[1].bytes == bytes("abc"))
        #expect(node.elements[9].bytes == [0, 1, 2])
        #expect(node.elements[7].bytes == huge)
        // Every value says where it stands, header included.
        var start = 1
        for (element, value) in zip(node.elements, values) {
            #expect(element.range == start..<start + value.count)
            start += value.count
        }
        #expect(node.elements[0].elements.isEmpty)
    }

    @Test("Lists and maps are read with every width of count; a map is its keys and values in a row")
    func aggregates() throws {
        let inner = Pack.array([Pack.string("a"), [0x05]])
        let data = Pack.array([
            Pack.array([]), inner, Pack.array([inner, inner], width: 2), Pack.array([[0x01]], width: 4),
            Pack.map([Pack.string("k"), [0x01], Pack.string("l"), Pack.array([])]),
            Pack.map([Pack.string("k"), [0x02]], width: 2), Pack.map([Pack.string("k"), [0x03]], width: 4),
        ])
        let node = try PackNode.decode(data)
        #expect(node.elements.map(\.elements.count) == [0, 2, 2, 1, 4, 2, 2])
        #expect(node.elements[2].elements[1].elements[0].bytes == bytes("a"))
        #expect(node.elements[4].elements.map { $0.bytes.map(text) } == ["k", nil, "l", nil])
        #expect(integers(node.elements[6]) == [3])
        #expect(node.elements[0].bytes == nil)

        // A value in the middle of a serialization is read from where it starts.
        let second = try PackNode.decode(data, at: node.elements[1].range.lowerBound)
        #expect(second.range == node.elements[1].range)
        #expect(second.elements[0].bytes == bytes("a"))
    }

    @Test("A serialization that is cut off is an error wherever it is cut")
    func cutOff() throws {
        let data = Pack.array([
            Pack.string("abc"), Pack.string(String(repeating: "b", count: 40)), Pack.binary([1, 2, 3], width: 2),
            Pack.binary([1, 2, 3], width: 4), [0xcf] + Pack.length(77, 8), [0xe0, 0x01], [0xca, 1, 2, 3, 4],
            [0xcb, 1, 2, 3, 4, 5, 6, 7, 8], Pack.array([[0x01], [0x02]], width: 2),
            Pack.map([Pack.string("k"), [0x02]], width: 4), [0xc0],
        ])
        #expect(try PackNode.decode(data).elements.count == 11)
        for count in 0..<data.count {
            #expect(throws: PorterError.self, "cut after \(count) bytes") {
                try PackNode.decode(Array(data.prefix(count)))
            }
        }
        #expect(throws: PorterError.self) { try PackNode.decode(data, at: data.count) }
        // Also where the value that is cut is the last one, and one that is only passed over.
        for last in [[0xca, 1, 2, 3, 4], [0xcb, 1, 2, 3, 4, 5, 6, 7, 8]] as [[UInt8]] {
            let data = Pack.array([[0x01], last])
            #expect(try PackNode.decode(data).range == 0..<data.count)
            for count in 2..<data.count {
                #expect(throws: PorterError.self, "cut after \(count) bytes") {
                    try PackNode.decode(Array(data.prefix(count)))
                }
            }
        }
    }

    @Test(
        "A tag that Swift Build does not write is an error",
        arguments: [0xc1, 0xc7, 0xcc, 0xd0, 0xd4, 0xe1, 0xff] as [UInt8])
    func unknownTags(tag: UInt8) {
        #expect(throws: PorterError.self) { try PackNode.decode([0x92, 0x01, tag, 0x00, 0x00]) }
        #expect(throws: PorterError.self) {
            try PackNode.replacing(in: [0x92, tag, 0x00] + Pack.string("needle"), finding: [bytes("needle")]) { _ in 1 }
        }
    }
}

@Suite("Replacing in MessagePack with another length")
struct MessagePackReplacingTests {
    /// Replaces `old` by `new` in a value and says how often.
    private func replace(_ old: String, _ new: String) -> (inout [UInt8]) -> Int {
        { value in value.replace(bytes(old), with: bytes(new)) }
    }

    @Test("A value that grows or shrinks gets the header of its new length")
    func rewritesHeaders() throws {
        let short = "/b/pch-9/a.h"  // 12 bytes
        let nearLimit = String(repeating: "x", count: 19) + "/b/pch-9/a.h"  // 31 bytes, 32 afterwards
        let atLimit = String(repeating: "x", count: 20) + "/b/pch-10/a.h"  // 33 bytes, 32 afterwards
        let nearByte = String(repeating: "y", count: 243) + "/b/pch-9/a.h"  // 255 bytes, 256 afterwards
        let data = Pack.array([
            Pack.string(short), Pack.string(nearLimit), Pack.string(nearByte), [0x07], Pack.binary(bytes(short)),
            Pack.binary(bytes(nearByte)), Pack.string("untouched"), Pack.map([Pack.string("pch-9"), [0xc0]]),
        ])
        let grown = try #require(
            try PackNode.replacing(in: data, finding: [bytes("pch-9")], replace("pch-9", "pch-10")))
        let expected = Pack.array([
            Pack.string("/b/pch-10/a.h"), Pack.string(String(repeating: "x", count: 19) + "/b/pch-10/a.h"),
            Pack.string(String(repeating: "y", count: 243) + "/b/pch-10/a.h"), [0x07],
            Pack.binary(bytes("/b/pch-10/a.h")),
            Pack.binary(bytes(String(repeating: "y", count: 243) + "/b/pch-10/a.h")),
            Pack.string("untouched"), Pack.map([Pack.string("pch-10"), [0xc0]]),
        ])
        #expect(grown == expected)
        // The headers really are other ones: a short string became one with a length byte, and so on.
        #expect(grown.count == data.count + 6 + 1 + 1 + 1)
        let node = try PackNode.decode(grown)
        #expect(node.elements.count == 8)
        #expect(node.elements[1].bytes?.count == 32)

        let shrunk = try #require(
            try PackNode.replacing(
                in: Pack.array([Pack.string(atLimit), Pack.string("pch-10", width: 2)]), finding: [bytes("pch-10")],
                replace("pch-10", "pch-9")))
        #expect(
            shrunk
                == Pack.array([Pack.string(String(repeating: "x", count: 20) + "/b/pch-9/a.h"), Pack.string("pch-9")]))
    }

    @Test("A value of more than 65535 bytes gets a length of four bytes")
    func longValues() throws {
        let filler = String(repeating: "z", count: 0xffff - 5)
        let data = Pack.array([Pack.string(filler + "pch-9"), Pack.binary(bytes(filler + "pch-9"))])
        let grown = try #require(
            try PackNode.replacing(in: data, finding: [bytes("pch-9")], replace("pch-9", "pch-10")))
        #expect(grown == Pack.array([Pack.string(filler + "pch-10"), Pack.binary(bytes(filler + "pch-10"))]))
        #expect(grown.count == data.count + 2 + 4)
    }

    @Test("Only the values that hold what is looked for are offered, and nothing changes without a replacement")
    func leavesTheRest() throws {
        let data = Pack.array([
            Pack.string("alpha"), Pack.string("beta needle"), [0xcf] + Pack.length(1, 8), Pack.string("gamma"),
            Pack.binary(bytes("needle too")), [0xca, 0, 0, 0, 0], [0xcb, 0, 0, 0, 0, 0, 0, 0, 0], [0xe0, 0x01],
            Pack.array([Pack.string("deep needle")], width: 2), Pack.map([Pack.string("needle"), [0x01]], width: 4),
        ])
        var offered: [String] = []
        let result = try PackNode.replacing(in: data, finding: [bytes("needle")]) { value in
            offered.append(text(value))
            return 0
        }
        #expect(result == nil)
        #expect(offered == ["beta needle", "needle too", "deep needle", "needle"])
        #expect(try PackNode.replacing(in: data, finding: [bytes("absent")]) { _ in 1 } == nil)
        #expect(try PackNode.replacing(in: data, finding: [[]]) { _ in 1 } == nil)
        #expect(try PackNode.replacing(in: [], finding: [bytes("needle")]) { _ in 1 } == nil)

        // What is looked for can stand in a header's bytes as well; that is no value.
        let inHeader = Pack.array([[0xcf] + bytes("needle!!"), Pack.string("plain")])
        #expect(try PackNode.replacing(in: inHeader, finding: [bytes("needle")]) { _ in 1 } == nil)
    }

    @Test("A value that is no text is not rewritten: it may carry lengths of its own")
    func refusesNestedSerializations() {
        let nested = Pack.binary([0x92, 0x01] + Pack.string("pch-9"))
        #expect(throws: PorterError.self) {
            try PackNode.replacing(in: Pack.array([nested]), finding: [bytes("pch-9")]) { value in
                value.replace(bytes("pch-9"), with: bytes("pch-10"))
            }
        }
    }

    @Test("A serialization that is cut off is an error")
    func cutOff() throws {
        let data = Pack.array([Pack.string("first needle"), Pack.string(String(repeating: "n", count: 40) + "needle")])
        for count in [data.count - 1, data.count - 30, 15] {
            #expect(throws: PorterError.self, "cut after \(count) bytes") {
                try PackNode.replacing(in: Array(data.prefix(count)), finding: [bytes("needle")]) { _ in 1 }
            }
        }
    }
}

extension Array where Element == UInt8 {
    /// Replaces every occurrence and returns how many there were.
    fileprivate mutating func replace(_ old: [UInt8], with new: [UInt8]) -> Int {
        var result: [UInt8] = []
        var count = 0
        var index = 0
        while index < self.count {
            if index + old.count <= self.count, Array(self[index..<index + old.count]) == old {
                result += new
                index += old.count
                count += 1
            } else {
                result.append(self[index])
                index += 1
            }
        }
        self = result
        return count
    }
}
