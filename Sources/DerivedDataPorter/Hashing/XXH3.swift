/// XXH3 (64-bit, seed 0, default secret). Current LLVM uses it for `hash_value(StringRef)`,
/// which is what names index-store unit files after their output path.
enum XXH3 {
    private static let secret: [UInt8] = [
        0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
        0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
        0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
        0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
        0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
        0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
        0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
        0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31, 0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
        0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
        0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
        0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
        0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
    ]
    private static let prime32No1: UInt64 = 0x9E37_79B1
    private static let prime32No2: UInt64 = 0x85EB_CA77
    private static let prime32No3: UInt64 = 0xC2B2_AE3D
    private static let prime64No1: UInt64 = 0x9E37_79B1_85EB_CA87
    private static let prime64No2: UInt64 = 0xC2B2_AE3D_27D4_EB4F
    private static let prime64No3: UInt64 = 0x1656_67B1_9E37_79F9
    private static let prime64No4: UInt64 = 0x85EB_CA77_C2B2_AE63
    private static let prime64No5: UInt64 = 0x27D4_EB2F_1656_67C5
    private static let primeMX1: UInt64 = 0x1656_6791_9E37_79F9
    private static let primeMX2: UInt64 = 0x9FB2_1C65_1E98_DF25

    static func hash(_ string: String) -> UInt64 { hash(Array(string.utf8)) }

    static func hash(_ input: [UInt8]) -> UInt64 {
        let length = input.count
        let len = UInt64(length)
        func in64(_ offset: Int) -> UInt64 { read64(input, offset) }
        func in32(_ offset: Int) -> UInt64 { UInt64(read32(input, offset)) }
        func key(_ offset: Int) -> UInt64 { read64(secret, offset) }

        switch length {
        case 0:
            return avalanche64(key(56) ^ key(64))
        case 1...3:
            let combined =
                UInt64(input[0]) << 16 | UInt64(input[length >> 1]) << 24 | UInt64(input[length - 1]) | len << 8
            let flip = UInt64(read32(secret, 0) ^ read32(secret, 4))
            return avalanche64(combined ^ flip)
        case 4...8:
            let flip = key(8) ^ key(16)
            var mixed = (in32(length - 4) &+ (in32(0) << 32)) ^ flip
            mixed ^= rotl(mixed, 49) ^ rotl(mixed, 24)
            mixed = mixed &* primeMX2
            mixed ^= (mixed >> 35) &+ len
            mixed = mixed &* primeMX2
            return mixed ^ (mixed >> 28)
        case 9...16:
            let low = in64(0) ^ (key(24) ^ key(32))
            let high = in64(length - 8) ^ (key(40) ^ key(48))
            return avalanche(len &+ low.byteSwapped &+ high &+ fold(low, high))
        case 17...128:
            var acc = len &* prime64No1
            if length > 32 {
                if length > 64 {
                    if length > 96 {
                        acc = acc &+ mix16(input, 48, 96) &+ mix16(input, length - 64, 112)
                    }
                    acc = acc &+ mix16(input, 32, 64) &+ mix16(input, length - 48, 80)
                }
                acc = acc &+ mix16(input, 16, 32) &+ mix16(input, length - 32, 48)
            }
            acc = acc &+ mix16(input, 0, 0) &+ mix16(input, length - 16, 16)
            return avalanche(acc)
        case 129...240:
            var acc = len &* prime64No1
            for round in 0..<8 { acc = acc &+ mix16(input, 16 * round, 16 * round) }
            acc = avalanche(acc)
            for round in 8..<(length / 16) { acc = acc &+ mix16(input, 16 * round, 16 * (round - 8) + 3) }
            acc = acc &+ mix16(input, length - 16, 136 - 17)
            return avalanche(acc)
        default:
            var acc: [UInt64] = [
                prime32No3, prime64No1, prime64No2, prime64No3, prime64No4, prime32No2, prime64No5, prime32No1,
            ]
            func accumulate(_ offset: Int, _ secretOffset: Int) {
                for lane in 0..<8 {
                    let value = in64(offset + 8 * lane)
                    let keyed = value ^ key(secretOffset + 8 * lane)
                    acc[lane ^ 1] = acc[lane ^ 1] &+ value
                    acc[lane] = acc[lane] &+ (keyed & 0xFFFF_FFFF) &* (keyed >> 32)
                }
            }
            let stripesPerBlock = (secret.count - 64) / 8
            let blockLength = 64 * stripesPerBlock
            let blocks = (length - 1) / blockLength
            for block in 0..<blocks {
                for stripe in 0..<stripesPerBlock { accumulate(block * blockLength + stripe * 64, stripe * 8) }
                for lane in 0..<8 {
                    var value = acc[lane]
                    value ^= value >> 47
                    value ^= key(secret.count - 64 + 8 * lane)
                    acc[lane] = value &* prime32No1
                }
            }
            let stripes = ((length - 1) - blockLength * blocks) / 64
            for stripe in 0..<stripes { accumulate(blocks * blockLength + stripe * 64, stripe * 8) }
            accumulate(length - 64, secret.count - 64 - 7)
            var result = len &* prime64No1
            for pair in 0..<4 {
                result =
                    result &+ fold(acc[2 * pair] ^ key(11 + 16 * pair), acc[2 * pair + 1] ^ key(11 + 16 * pair + 8))
            }
            return avalanche(result)
        }
    }

    private static func read64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    private static func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private static func rotl(_ value: UInt64, _ count: UInt64) -> UInt64 { (value << count) | (value >> (64 - count)) }

    private static func fold(_ left: UInt64, _ right: UInt64) -> UInt64 {
        let product = left.multipliedFullWidth(by: right)
        return product.low ^ product.high
    }

    private static func mix16(_ input: [UInt8], _ offset: Int, _ secretOffset: Int) -> UInt64 {
        fold(
            read64(input, offset) ^ read64(secret, secretOffset),
            read64(input, offset + 8) ^ read64(secret, secretOffset + 8))
    }

    private static func avalanche(_ value: UInt64) -> UInt64 {
        var mixed = value
        mixed ^= mixed >> 37
        mixed = mixed &* primeMX1
        return mixed ^ (mixed >> 32)
    }

    private static func avalanche64(_ value: UInt64) -> UInt64 {
        var mixed = value
        mixed ^= mixed >> 33
        mixed = mixed &* prime64No2
        mixed ^= mixed >> 29
        mixed = mixed &* prime64No3
        return mixed ^ (mixed >> 32)
    }
}
