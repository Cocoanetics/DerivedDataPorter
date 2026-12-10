// The names are those of LLVM's code, so that the two can be read side by side.
// swiftlint:disable identifier_name

/// LLVM's `hash_value` / `hash_combine` (ADT/Hashing.h) with the fixed seed, as vendored by llbuild.
/// llbuild stores rule signatures computed with it in `build.db`.
enum LLVMHash {
    static let seed: UInt64 = 0xff51_afd7_ed55_8ccd
    private static let k0: UInt64 = 0xc3a5_c85c_97cb_3127
    private static let k1: UInt64 = 0xb492_b66f_be98_f273
    private static let k2: UInt64 = 0x9ae1_6a3b_2f90_404f
    private static let k3: UInt64 = 0xc949_d7c7_509e_6557

    /// `llvm::hash_value(StringRef)`
    static func hash(_ bytes: [UInt8]) -> UInt64 {
        bytes.withUnsafeBufferPointer { hash(UnsafeRawBufferPointer($0)) }
    }

    static func hash(_ string: String) -> UInt64 {
        hash(Array(string.utf8))
    }

    static func hash(_ s: UnsafeRawBufferPointer) -> UInt64 {
        let length = s.count
        guard length > 64 else { return hashShort(s, seed) }
        var state = State(s, seed)
        var offset = 64
        let alignedEnd = length & ~63
        while offset != alignedEnd {
            state.mix(UnsafeRawBufferPointer(rebasing: s[offset...]))
            offset += 64
        }
        if length & 63 != 0 { state.mix(UnsafeRawBufferPointer(rebasing: s[(length - 64)...])) }
        return state.finalize(length)
    }

    /// `llvm::hash_combine(uint64_t, StringRef)`: the value and the string's hash, 16 bytes.
    static func combine(_ value: UInt64, _ string: [UInt8]) -> UInt64 {
        combine(value, hashOfString: hash(string))
    }

    static func combine(_ value: UInt64, hashOfString: UInt64) -> UInt64 {
        withUnsafeBytes(of: (value.littleEndian, hashOfString.littleEndian)) { hashShort($0, seed) }
    }

    /// `llvm::hash_combine(uint64_t, bool)`: the value and one byte, 9 bytes.
    static func combine(_ value: UInt64, _ flag: Bool) -> UInt64 {
        var buffer = [UInt8](repeating: 0, count: 9)
        withUnsafeBytes(of: value.littleEndian) { buffer.replaceSubrange(0..<8, with: $0) }
        buffer[8] = flag ? 1 : 0
        return buffer.withUnsafeBytes { hashShort($0, seed) }
    }

    private static func fetch64(_ s: UnsafeRawBufferPointer, _ offset: Int) -> UInt64 {
        UInt64(littleEndian: s.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    private static func fetch32(_ s: UnsafeRawBufferPointer, _ offset: Int) -> UInt64 {
        UInt64(UInt32(littleEndian: s.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }

    private static func rotate(_ value: UInt64, _ shift: Int) -> UInt64 {
        shift == 0 ? value : (value >> UInt64(shift)) | (value << UInt64(64 - shift))
    }

    private static func shiftMix(_ value: UInt64) -> UInt64 { value ^ (value >> 47) }

    private static func hash16(_ low: UInt64, _ high: UInt64) -> UInt64 {
        let multiplier: UInt64 = 0x9ddf_ea08_eb38_2d69
        var a = (low ^ high) &* multiplier
        a ^= a >> 47
        var b = (high ^ a) &* multiplier
        b ^= b >> 47
        return b &* multiplier
    }

    private static func hashShort(_ s: UnsafeRawBufferPointer, _ seed: UInt64) -> UInt64 {
        let length = s.count
        let len = UInt64(length)
        switch length {
        case 0:
            return k2 ^ seed
        case 1...3:
            let a = UInt32(s[0]), b = UInt32(s[length >> 1]), c = UInt32(s[length - 1])
            let y = a &+ (b << 8)
            let z = UInt32(length) &+ (c << 2)
            return shiftMix(UInt64(y) &* k2 ^ UInt64(z) &* k3 ^ seed) &* k2
        case 4...8:
            return hash16(len &+ (fetch32(s, 0) << 3), seed ^ fetch32(s, length - 4))
        case 9...16:
            let a = fetch64(s, 0), b = fetch64(s, length - 8)
            return hash16(seed ^ a, rotate(b &+ len, length)) ^ b
        case 17...32:
            let a = fetch64(s, 0) &* k1
            let b = fetch64(s, 8)
            let c = fetch64(s, length - 8) &* k2
            let d = fetch64(s, length - 16) &* k0
            return hash16(
                rotate(a &- b, 43) &+ rotate(c ^ seed, 30) &+ d,
                a &+ rotate(b ^ k3, 20) &- c &+ len &+ seed)
        default:
            var z = fetch64(s, 24)
            var a = fetch64(s, 0) &+ (len &+ fetch64(s, length - 16)) &* k0
            var b = rotate(a &+ z, 52)
            var c = rotate(a, 37)
            a = a &+ fetch64(s, 8)
            c = c &+ rotate(a, 7)
            a = a &+ fetch64(s, 16)
            let vf = a &+ z
            let vs = b &+ rotate(a, 31) &+ c
            a = fetch64(s, 16) &+ fetch64(s, length - 32)
            z = fetch64(s, length - 8)
            b = rotate(a &+ z, 52)
            c = rotate(a, 37)
            a = a &+ fetch64(s, length - 24)
            c = c &+ rotate(a, 7)
            a = a &+ fetch64(s, length - 16)
            let wf = a &+ z
            let ws = b &+ rotate(a, 31) &+ c
            let r = shiftMix((vf &+ ws) &* k2 &+ (wf &+ vs) &* k0)
            return shiftMix((seed ^ (r &* k0)) &+ vs) &* k2
        }
    }

    private struct State {
        var h0: UInt64, h1: UInt64, h2: UInt64, h3: UInt64, h4: UInt64, h5: UInt64, h6: UInt64

        init(_ s: UnsafeRawBufferPointer, _ seed: UInt64) {
            h0 = 0
            h1 = seed
            h2 = hash16(seed, k1)
            h3 = rotate(seed ^ k1, 49)
            h4 = seed &* k1
            h5 = shiftMix(seed)
            h6 = hash16(h4, h5)
            mix(s)
        }

        private static func mix32(_ s: UnsafeRawBufferPointer, _ offset: Int, _ a: inout UInt64, _ b: inout UInt64) {
            a = a &+ fetch64(s, offset)
            let c = fetch64(s, offset + 24)
            b = rotate(b &+ a &+ c, 21)
            let d = a
            a = a &+ fetch64(s, offset + 8) &+ fetch64(s, offset + 16)
            b = b &+ rotate(a, 44) &+ d
            a = a &+ c
        }

        mutating func mix(_ s: UnsafeRawBufferPointer) {
            h0 = rotate(h0 &+ h1 &+ h3 &+ fetch64(s, 8), 37) &* k1
            h1 = rotate(h1 &+ h4 &+ fetch64(s, 48), 42) &* k1
            h0 ^= h6
            h1 = h1 &+ h3 &+ fetch64(s, 40)
            h2 = rotate(h2 &+ h5, 33) &* k1
            h3 = h4 &* k1
            h4 = h0 &+ h5
            State.mix32(s, 0, &h3, &h4)
            h5 = h2 &+ h6
            h6 = h1 &+ fetch64(s, 16)
            State.mix32(s, 32, &h5, &h6)
            swap(&h2, &h0)
        }

        func finalize(_ length: Int) -> UInt64 {
            hash16(
                hash16(h3, h5) &+ shiftMix(h1) &* k1 &+ h2,
                hash16(h4, h6) &+ shiftMix(UInt64(length)) &* k1 &+ h0)
        }
    }
}
// swiftlint:enable identifier_name
