import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Names the compilers and Xcode derive from paths")
struct HashTests {
    @Test("An index unit gets the name clang and the Swift compiler give it")
    func unitNames() throws {
        let rows = try Fixture.rows("unit-names.tsv")
        for row in rows {
            try #require(row.count == 3)
            #expect(
                BuildFolder.indexUnitName(forOutputPath: row[1]) == row[2],
                "\(row[0]), an output path of \(row[1].utf8.count) bytes")
        }
        #expect(Set(rows.map { $0[0] }) == ["clang", "swiftc"])
        // The hash takes another way at each of these lengths, so each is among the paths.
        let lengths = Set(rows.map { $0[1].utf8.count })
        #expect(lengths.isSuperset(of: [2, 3, 4, 8, 9, 16, 17, 128, 129, 240, 241, 1024, 1025]))
        #expect(rows.contains { $0[1].utf8.count != $0[1].count })
    }

    @Test("The hash of nothing is the one XXH3 publishes")
    func emptyInput() {
        #expect(XXH3.hash([UInt8]()) == 0x2D06_8005_38D3_94C2)
        #expect(XXH3.hash("") == XXH3.hash([UInt8]()))
    }

    @Test("Xcode's folder for a project ends in the letters Xcode derives from the project's path")
    func xcodeFolders() throws {
        let rows = try Fixture.rows("xcode-folders.tsv")
        try #require(rows.count >= 2)
        for row in rows {
            try #require(row.count == 2)
            let project = URL(fileURLWithPath: row[0]).deletingPathExtension().lastPathComponent
            #expect(project + "-" + BuildFolder.xcodeFolderSuffix(forPath: row[0]) == row[1])
        }
        // A path counts as it is once it is tidied.
        let path = rows[0][0]
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        #expect(BuildFolder.xcodeFolderSuffix(forPath: path + "/") == BuildFolder.xcodeFolderSuffix(forPath: path))
        #expect(
            BuildFolder.xcodeFolderSuffix(forPath: folder + "/./x/../" + name)
                == BuildFolder.xcodeFolderSuffix(forPath: path))
        #expect(BuildFolder.xcodeFolderSuffix(forPath: folder) != BuildFolder.xcodeFolderSuffix(forPath: path))
    }
}
