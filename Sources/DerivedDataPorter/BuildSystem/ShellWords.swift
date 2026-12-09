extension ModuleRelocator {
    /// Splits a line as a shell would: words separated by spaces, with quotes and backslashes.
    /// The driver prints its jobs this way and puts what belongs into a job's environment after a
    /// bare `#`; those words come back as `comment`.
    static func shellWords(_ line: Substring) -> (words: [String], comment: [String]) {
        var words: [String] = []
        var comment: [String]?
        var current: [UInt8] = []
        var isOpen = false
        var isBare = true
        var quote: UInt8?
        func close() {
            guard isOpen else { return }
            let word = String(decoding: current, as: UTF8.self)
            if comment != nil {
                comment?.append(word)
            } else if isBare, word == "#" {
                comment = []
            } else {
                words.append(word)
            }
            current = []
            isOpen = false
            isBare = true
        }
        var bytes = line.utf8.makeIterator()
        while let byte = bytes.next() {
            if let open = quote {
                if byte == open {
                    quote = nil
                } else if byte == UInt8(ascii: "\\"), open == UInt8(ascii: "\""), let next = bytes.next() {
                    current.append(next)
                } else {
                    current.append(byte)
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                quote = byte
                isOpen = true
                isBare = false
            case UInt8(ascii: "\\"):
                if let next = bytes.next() { current.append(next) }
                isOpen = true
                isBare = false
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"):
                close()
            default:
                current.append(byte)
                isOpen = true
            }
        }
        close()
        return (words, comment ?? [])
    }
}
