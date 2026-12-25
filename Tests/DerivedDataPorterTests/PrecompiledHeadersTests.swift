import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Folders of precompiled headers")
struct PrecompiledHeadersTests {
    @Test("A folder gets back the number it had at a place before", arguments: [true, false])
    func returnsToFormerNumber(isLinked: Bool) throws {
        try withScratchFolder { root in
            let parent = root + "/" + PrecompiledHeaders.folderName
            try write("of the last build", to: parent + "/4567/Prefix.pch.gch")
            if isLinked {
                try FileManager.default.createSymbolicLink(atPath: parent + "/123", withDestinationPath: "4567")
            } else {
                try write("from before it", to: parent + "/123/Prefix.pch.gch")
            }

            var outcome = PrecompiledHeaders.Outcome()
            let folder = PrecompiledHeaders.Folder(parent: parent, oldNumber: "4567", newNumber: "123")
            #expect(PrecompiledHeaders.rename([folder], outcome: &outcome).count == 1)
            #expect(outcome.notes == [])
            #expect(try contents(of: parent + "/123/Prefix.pch.gch") == bytes("of the last build"))
            #expect(throws: (any Error).self) {
                try FileManager.default.destinationOfSymbolicLink(atPath: parent + "/123")
            }
            // The number has another length now, and what could not be rewritten finds it by a link.
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: parent + "/4567") == "123")
        }
    }
}
