import Foundation

/// A JSON value that keeps object keys in file order, which llbuild's manifest relies on.
indirect enum OrderedJSON {
    case object([(key: String, value: OrderedJSON)])
    case array([OrderedJSON])
    case string(String)
    case other(String)

    subscript(key: String) -> OrderedJSON? {
        guard case .object(let members) = self else { return nil }
        return members.first { $0.key == key }?.value
    }

    var members: [(key: String, value: OrderedJSON)] {
        if case .object(let members) = self { return members }
        return []
    }

    var strings: [String] {
        guard case .array(let elements) = self else { return [] }
        return elements.compactMap { if case .string(let string) = $0 { string } else { nil } }
    }

    var string: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    var isTrue: Bool {
        if case .other(let literal) = self { return literal == "true" }
        return false
    }

    init(data: Data) throws {
        var parser = Parser(bytes: Array(data))
        self = try parser.value()
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        /// The byte at the current position; nil at the end, where a file that is cut off ends.
        private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 }
        }

        mutating func expect(_ byte: UInt8) throws {
            skipSpace()
            guard index < bytes.count, bytes[index] == byte else {
                throw PorterError("Malformed JSON at byte \(index)")
            }
            index += 1
        }

        mutating func value() throws -> OrderedJSON {
            skipSpace()
            guard index < bytes.count else { throw PorterError("Unexpected end of JSON") }
            switch bytes[index] {
            case UInt8(ascii: "{"):
                index += 1
                var members: [(key: String, value: OrderedJSON)] = []
                skipSpace()
                if current == UInt8(ascii: "}") { index += 1; return .object(members) }
                while true {
                    skipSpace()
                    let key = try stringLiteral()
                    try expect(UInt8(ascii: ":"))
                    members.append((key, try value()))
                    skipSpace()
                    if current == UInt8(ascii: ",") { index += 1; continue }
                    try expect(UInt8(ascii: "}"))
                    return .object(members)
                }
            case UInt8(ascii: "["):
                index += 1
                var elements: [OrderedJSON] = []
                skipSpace()
                if current == UInt8(ascii: "]") { index += 1; return .array(elements) }
                while true {
                    elements.append(try value())
                    skipSpace()
                    if current == UInt8(ascii: ",") { index += 1; continue }
                    try expect(UInt8(ascii: "]"))
                    return .array(elements)
                }
            case UInt8(ascii: "\""):
                return .string(try stringLiteral())
            default:
                let start = index
                while index < bytes.count, !",]} \n\r\t".utf8.contains(bytes[index]) { index += 1 }
                return .other(String(decoding: bytes[start..<index], as: UTF8.self))
            }
        }

        mutating func stringLiteral() throws -> String {
            try expect(UInt8(ascii: "\""))
            let start = index
            var hasEscape = false
            while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                if bytes[index] == UInt8(ascii: "\\") { hasEscape = true; index += 1 }
                index += 1
            }
            guard index < bytes.count else { throw PorterError("Unterminated JSON string at byte \(start)") }
            let raw = bytes[start..<index]
            index += 1
            guard hasEscape else { return String(decoding: raw, as: UTF8.self) }
            // Let Foundation resolve the escapes of this one literal.
            let literal = Data([UInt8(ascii: "\"")] + raw + [UInt8(ascii: "\"")])
            guard let decoded = try JSONSerialization.jsonObject(with: literal, options: .fragmentsAllowed) as? String
            else {
                throw PorterError("Malformed JSON string at byte \(start)")
            }
            return decoded
        }
    }
}
