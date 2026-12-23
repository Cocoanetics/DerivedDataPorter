import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Patching files")
struct FilePatcherTests {
    private let moved = BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppB"))

    @Test("Occurrences are found in the order they stand in the file, the longest path first")
    func matches() throws {
        try withScratchFolder { folder in
            let mapping = try PathMapping(pairs: [
                .init(old: "/work/AppA", new: "/work/AppB"),
                .init(old: "/work/AppA-build", new: "/work/AppB-build"),
            ])
            try write(#"x /work/AppA-build/a /work/AppA/b \/work\/AppA /work/App"#, to: folder + "/file")
            let found = try FilePatcher.matches(of: mapping.patterns, inFileAt: folder + "/file")
            #expect(found.map(\.offset) == [2, 21, 34])
            #expect(found.map { text($0.pattern.old) } == ["/work/AppA-build", "/work/AppA", #"\/work\/AppA"#])

            try write([UInt8](), to: folder + "/empty")
            #expect(try FilePatcher.matches(of: mapping.patterns, inFileAt: folder + "/empty").isEmpty)
            #expect(throws: PorterError.self) {
                _ = try FilePatcher.matches(of: mapping.patterns, inFileAt: folder + "/missing")
            }
        }
    }

    @Test("Patterns that begin alike are told apart where they differ")
    func patternsThatBeginAlike() throws {
        try withScratchFolder { folder in
            let patterns = [
                BytePattern(old: bytes("/work/Apple"), new: bytes("/work/Grape")),
                BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppB")),
                BytePattern(old: bytes("AppA/"), new: bytes("AppB/")),
            ]
            try write("/work/Apple/x /work/AppA/y /work/Apps/z AppA/w", to: folder + "/file")
            #expect(try FilePatcher.patch(fileAt: folder + "/file", patterns: patterns) == 3)
            #expect(text(try contents(of: folder + "/file")) == "/work/Grape/x /work/AppB/y /work/Apps/z AppB/w")
        }
    }

    @Test("Where the longest pattern does not count, a shorter one that begins alike can")
    func fallsThroughToAShorterPattern() throws {
        try withScratchFolder { folder in
            let patterns = [
                BytePattern(old: bytes("/work/AppA-build"), new: bytes("/work/AppB-store"), context: .wholePath),
                BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppB")),
            ]
            try write("/work/AppA-builder/x /work/AppA-build/y", to: folder + "/file")
            let found = try FilePatcher.matches(of: patterns, inFileAt: folder + "/file")
            #expect(found.map(\.offset) == [0, 21])
            #expect(found.map(\.pattern.old.count) == [10, 16])
            #expect(try FilePatcher.patch(fileAt: folder + "/file", patterns: patterns) == 2)
            #expect(text(try contents(of: folder + "/file")) == "/work/AppB-builder/x /work/AppB-store/y")
        }
    }

    @Test("The path of a folder beside the moved one stays in a file")
    func neighbourStays() throws {
        try withScratchFolder { folder in
            let mapping = try PathMapping(pairs: [
                .init(old: "/work/AppA", new: "/work/AppB", siblings: .init(ofOld: [bytes("Shared")]))
            ])
            let file = folder + "/task-store.msgpack"
            // Text, a C string, JSON, and MessagePack values with their lengths before them.
            let before =
                bytes("-I/work/AppA/include -I/work/AppAShared/include") + [0] + bytes("/work/AppAShared") + [0]
                + bytes(#"{"a":"\/work\/AppA\/x","b":"\/work\/AppAShared\/y"}"#)
                + [0xaa] + bytes("/work/AppA") + [0xb0] + bytes("/work/AppAShared") + [0xaa] + bytes("/work/AppA")
                + bytes("Shared")
            let after =
                bytes("-I/work/AppB/include -I/work/AppAShared/include") + [0] + bytes("/work/AppAShared") + [0]
                + bytes(#"{"a":"\/work\/AppB\/x","b":"\/work\/AppAShared\/y"}"#)
                + [0xaa] + bytes("/work/AppB") + [0xb0] + bytes("/work/AppAShared") + [0xaa] + bytes("/work/AppB")
                + bytes("Shared")
            try write(before, to: file)
            #expect(try FilePatcher.patch(fileAt: file, patterns: mapping.patterns) == 4)
            #expect(try contents(of: file) == after)
        }
    }

    @Test("A file is patched in place: it keeps its inode, permissions, size and times")
    func patchesInPlace() throws {
        try withScratchFolder { folder in
            let file = folder + "/main.d"
            try write("/work/AppA/main.o: /work/AppA/main.c\n", to: file)
            #expect(chmod(file, 0o640) == 0)
            try setModificationTime(of: file, seconds: 1_700_000_000, nanoseconds: 987_654_321)
            let before = try FileState(file)

            #expect(try FilePatcher.patch(fileAt: file, patterns: [moved]) == 2)
            #expect(text(try contents(of: file)) == "/work/AppB/main.o: /work/AppB/main.c\n")
            #expect(try FileState(file) == before)
            #expect(before.modified == [1_700_000_000, 987_654_321])
        }
    }

    @Test("A file that may not be written is patched and may not be written afterwards")
    func patchesReadOnlyFiles() throws {
        try withScratchFolder { folder in
            let file = folder + "/Package.swiftmodule"
            try write("/work/AppA/Sources", to: file)
            #expect(chmod(file, 0o444) == 0)
            try setModificationTime(of: file, seconds: 1_600_000_000)
            let before = try FileState(file)

            #expect(try FilePatcher.patch(fileAt: file, patterns: [moved]) == 1)
            #expect(text(try contents(of: file)) == "/work/AppB/Sources")
            #expect(try FileState(file) == before)
            #expect(before.permissions == 0o444)
        }
    }

    @Test("A file without an occurrence is not touched at all")
    func leavesOtherFilesAlone() throws {
        try withScratchFolder { folder in
            let file = folder + "/other"
            try write("/work/AppC/main.c and /work/App", to: file)
            #expect(chmod(file, 0o444) == 0)
            let before = try #require(FileStamp(path: file))
            #expect(try FilePatcher.patch(fileAt: file, patterns: [moved]) == 0)
            // Not even its permissions were changed and changed back.
            #expect(FileStamp(path: file) == before)

            try write([UInt8](), to: folder + "/empty")
            #expect(try FilePatcher.patch(fileAt: folder + "/empty", patterns: [moved]) == 0)
        }
    }

    @Test("Occurrences far apart are each written where they stand")
    func patchesLargeFiles() throws {
        try withScratchFolder { folder in
            // What is less than a block of 64 KiB apart is written together. A path with its file
            // name takes 19 bytes here, so two of the gaps put the next one just outside and just
            // inside the block of the one before.
            func file(_ checkout: String) -> [UInt8] {
                var result: [UInt8] = []
                for (index, gap) in [0, 1000, 70_000, 40, 65_517, 130_000, 65_516, 3].enumerated() {
                    result += [UInt8](repeating: UInt8(ascii: "a") + UInt8(index), count: gap)
                    result += bytes(checkout + "/file-\(index).c")
                }
                return result + [0x00, 0xff]
            }
            try write(file("/work/AppA"), to: folder + "/large")
            #expect(try FilePatcher.patch(fileAt: folder + "/large", patterns: [moved]) == 8)
            #expect(try contents(of: folder + "/large") == file("/work/AppB"))
        }
    }

    @Test("The hash of a path in a file name is replaced along with the paths")
    func replacesHashes() throws {
        try withScratchFolder { folder in
            let source = "/work/AppA/Sources/net/http.c"
            let oldHash = text(md5Hex(bytes(source)))
            let newHash = text(md5Hex(bytes("/work/AppB/Sources/net/http.c")))
            let hashes = PathHashes(nodes: [bytes(source), bytes("/work/AppA/build/http-\(oldHash).o")]) {
                $0.replacingOccurrences(of: "/work/AppA", with: "/work/AppB")
            }
            try #require(hashes.count == 1)

            let file = folder + "/manifest.json"
            try write("\(source) -o /work/AppA/build/http-\(oldHash).o -MF http-\(oldHash).d", to: file)
            let found = try FilePatcher.matches(of: [moved], hashes: hashes, inFileAt: file)
            #expect(found.map(\.offset) == [0, 33, 54, 98])
            #expect(try FilePatcher.patch(fileAt: file, patterns: [moved], hashes: hashes) == 4)
            #expect(
                text(try contents(of: file))
                    == "/work/AppB/Sources/net/http.c -o /work/AppB/build/http-\(newHash).o -MF http-\(newHash).d")
        }
    }

    @Test("The scan that patches a file passes the places an index records, also inside a match")
    func scanRecordsCandidates() throws {
        try withScratchFolder { folder in
            let source = "/work/AppA/Sources/net/http.c"
            let oldHash = text(md5Hex(bytes(source)))
            let hashes = PathHashes(nodes: [bytes(source), bytes("/work/AppA/build/http-\(oldHash).o")]) {
                $0.replacingOccurrences(of: "/work/AppA", with: "/work/AppB")
            }
            let patterns = [
                BytePattern(old: bytes("/work/AppA/"), new: bytes("/work/AppB/")),
                BytePattern(old: bytes("AppA/"), new: bytes("AppB/")),
                BytePattern(
                    old: bytes("/work/AppA"), new: bytes("/work/AppB"), siblings: .init(ofOld: [bytes("Shared")])),
            ]
            let file = folder + "/file"
            try write("\(source) /work/AppAShared AppA/ x-\(oldHash).o -", to: file)
            let recorded = try #require(
                try withMappedData(at: file) { bytes, data in
                    FilePatcher.candidates(
                        of: FilePatcher.searchPrefixes(of: patterns), hashes: hashes, in: bytes, within: data)
                })
            #expect(recorded == [0, 6, 30, 47, 54])
            var passed: [Int]?
            let replaced = try FilePatcher.patch(fileAt: file, patterns: patterns, hashes: hashes) { candidates, _ in
                passed = candidates
            }
            #expect(passed == recorded)
            #expect(replaced == 3)
        }
    }

    @Test("A file gets contents of another length and stays the file it was")
    func replacesContents() throws {
        try withScratchFolder { folder in
            let file = folder + "/record.json"
            try write("a long record of a build", to: file)
            #expect(chmod(file, 0o444) == 0)
            try setModificationTime(of: file, seconds: 1_650_000_000)
            let before = try FileState(file)

            try FilePatcher.replaceContents(ofFileAt: file, with: bytes("short"))
            #expect(text(try contents(of: file)) == "short")
            let after = try FileState(file)
            #expect(after.inode == before.inode)
            #expect(after.permissions == 0o444)
            #expect(after.modified == before.modified)

            try FilePatcher.replaceContents(ofFileAt: file, with: bytes("and a much longer one than before"))
            #expect(text(try contents(of: file)) == "and a much longer one than before")
            #expect(throws: PorterError.self) {
                try FilePatcher.replaceContents(ofFileAt: folder + "/missing", with: [1])
            }
        }
    }

    @Test("A link is pointed at the new path; a link to somewhere else stays")
    func patchesLinks() throws {
        try withScratchFolder { folder in
            let mapping = try PathMapping(pairs: [
                .init(old: "/work/AppA", new: "/work/AppB", siblings: .init(ofOld: [bytes("Shared")]))
            ])
            func makeLink(_ name: String, to target: String) throws -> String {
                try FileManager.default.createSymbolicLink(atPath: folder + "/" + name, withDestinationPath: target)
                return folder + "/" + name
            }
            func target(_ link: String) throws -> String {
                try FileManager.default.destinationOfSymbolicLink(atPath: link)
            }
            let own = try makeLink("Tool", to: "/work/AppA/.build/out/Products/Debug/Tool")
            let neighbour = try makeLink("Shared", to: "/work/AppAShared/include")
            let relative = try makeLink("debug", to: "out/Products/Debug")

            #expect(try FilePatcher.patch(symlinkAt: own, mapping: mapping))
            #expect(try target(own) == "/work/AppB/.build/out/Products/Debug/Tool")
            #expect(try !FilePatcher.patch(symlinkAt: neighbour, mapping: mapping))
            #expect(try target(neighbour) == "/work/AppAShared/include")
            #expect(try !FilePatcher.patch(symlinkAt: relative, mapping: mapping))
            #expect(try target(relative) == "out/Products/Debug")
        }
    }

    @Test("An empty file is not mapped, a missing one is an error")
    func mapsFiles() throws {
        try withScratchFolder { folder in
            try write("abc", to: folder + "/file")
            try write([UInt8](), to: folder + "/empty")
            #expect(try withMappedFile(at: folder + "/file") { Array($0) } == bytes("abc"))
            #expect(try withMappedFile(at: folder + "/empty") { Array($0) } == nil)
            #expect(throws: PorterError.self) { try withMappedFile(at: folder + "/missing") { $0.count } }
        }
    }

    @Test("Only the parts of a sparse file that hold data are read, and what is in them is patched")
    func skipsHoles() throws {
        try withScratchFolder { folder in
            let file = folder + "/data.v1"
            let size = 256 << 20
            let places = [0, 100 << 20, 200 << 20 + 5]
            let descriptor = open(file, O_RDWR | O_CREAT, 0o644)
            try #require(descriptor >= 0)
            for place in places {
                let path = bytes("/work/AppA/obj-\(place).o")
                #expect(pwrite(descriptor, path, path.count, off_t(place)) == path.count)
            }
            #expect(ftruncate(descriptor, off_t(size)) == 0)
            var info = stat()
            #expect(fstat(descriptor, &info) == 0)
            let data = dataRanges(of: descriptor, info: info)
            // Data written past the size the ranges are taken for, as a file growing meanwhile has.
            let appended = bytes("/work/AppA/late.o")
            #expect(pwrite(descriptor, appended, appended.count, off_t(size + 64 << 20)) == appended.count)
            #expect(dataRanges(of: descriptor, info: info) == data)
            #expect(ftruncate(descriptor, off_t(size)) == 0)
            close(descriptor)

            // Each written place lies in a range; a volume without holes gives the whole file.
            for place in places { #expect(data.contains { $0.contains(place) }) }
            #expect(zip(data, data.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound })
            let isSparse = Int(info.st_blocks) * 512 < size
            if isSparse { #expect(data.reduce(0) { $0 + $1.count } < size / 16) } else { #expect(data == [0..<size]) }

            let tally = Tally()
            #expect(try FilePatcher.matches(of: [moved], inFileAt: file, tally: tally).map(\.offset) == places)
            #expect(isSparse ? tally["scannedBytes"] < size / 16 : tally["scannedBytes"] == size)
            #expect(try FilePatcher.patch(fileAt: file, patterns: [moved]) == 3)
            #expect(try FilePatcher.matches(of: [moved], inFileAt: file).isEmpty)
            let patched = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
            defer { try? patched.close() }
            try patched.seek(toOffset: UInt64(places[2]))
            #expect(text(Array(try patched.read(upToCount: 10) ?? Data())) == "/work/AppB")
        }
    }

    @Test("A file without holes is one range of data, an empty one none")
    func dataOfDenseFiles() throws {
        try withScratchFolder { folder in
            try write("/work/AppA/main.c", to: folder + "/file")
            try write([UInt8](), to: folder + "/empty")
            #expect(try withMappedData(at: folder + "/file") { $1 } == [0..<17])
            #expect(try withMappedData(at: folder + "/empty") { $1 } == nil)
        }
    }

    @Test("A stamp shows whether a file was written to or replaced")
    func stamps() throws {
        try withScratchFolder { folder in
            let file = folder + "/file"
            try write("abc", to: file)
            try setModificationTime(of: file, seconds: 1_700_000_000)
            let stamp = try #require(FileStamp(path: file))
            #expect(FileStamp(path: file) == stamp)
            #expect(stamp.size == 3)
            #expect(stamp.modified == 1_700_000_000_123_456_789)

            try setModificationTime(of: file, seconds: 1_700_000_001)
            #expect(FileStamp(path: file) != stamp)
            try FileManager.default.removeItem(atPath: file)
            #expect(FileStamp(path: file) == nil)
        }
    }

    @Test("Everything below a folder is listed by kind, without what is to be skipped")
    func listsTrees() throws {
        try withScratchFolder { folder in
            try write("1", to: folder + "/a/one.txt")
            try write("2", to: folder + "/a/b/two.txt")
            try write("3", to: folder + "/Logs/build.log")
            try write("4", to: folder + "/a/Logs/other.log")
            try makeFolder(folder + "/empty")
            try FileManager.default.createSymbolicLink(atPath: folder + "/a/link", withDestinationPath: "one.txt")
            try FileManager.default.createSymbolicLink(atPath: folder + "/a/dangling", withDestinationPath: "/missing")
            try FileManager.default.createSymbolicLink(atPath: folder + "/a/folder", withDestinationPath: "b")

            func names(_ paths: [String]) -> [String] { paths.map { String($0.dropFirst(folder.count)) }.sorted() }
            let everything = TreeListing(root: folder)
            #expect(
                names(everything.files) == ["/Logs/build.log", "/a/Logs/other.log", "/a/b/two.txt", "/a/one.txt"])
            // A link is listed as a link, whatever it points to, and not followed.
            #expect(names(everything.symlinks) == ["/a/dangling", "/a/folder", "/a/link"])
            #expect(names(everything.directories) == ["", "/Logs", "/a", "/a/Logs", "/a/b", "/empty"])

            let withoutLogs = TreeListing(root: folder, skipping: ["Logs"])
            #expect(names(withoutLogs.files) == ["/a/b/two.txt", "/a/one.txt"])
            #expect(names(withoutLogs.directories) == ["", "/a", "/a/b", "/empty"])
            #expect(TreeListing(root: folder + "/missing").files.isEmpty)
        }
    }

    @Test("A listing takes note of what was renamed, added and removed")
    func updatesListings() throws {
        try withScratchFolder { folder in
            try write("1", to: folder + "/a/one.txt")
            try write("2", to: folder + "/a/two.txt")
            try write("3", to: folder + "/cache/v1/data.mdb")
            try write("4", to: folder + "/cache/v10/keep.mdb")
            try write("5", to: folder + "/gone/five.txt")
            try write("7", to: folder + "/b/seven.txt")
            try FileManager.default.createSymbolicLink(atPath: folder + "/a/link", withDestinationPath: "two.txt")
            let listing = TreeListing(root: folder)
            #expect(listing.stamps.count == listing.files.count)
            #expect(zip(listing.files, listing.stamps).allSatisfy { $1 != nil && $1 == FileStamp(path: $0) })

            #expect(rename(folder + "/a/one.txt", folder + "/a/uno.txt") == 0)
            // A file that takes the place of another, and a file whose old name is a link now.
            #expect(rename(folder + "/a/uno.txt", folder + "/a/two.txt") == 0)
            #expect(rename(folder + "/cache/v10/keep.mdb", folder + "/a/kept.mdb") == 0)
            try FileManager.default.createSymbolicLink(atPath: folder + "/cache/v10/keep.mdb", withDestinationPath: "x")
            #expect(link(folder + "/a/two.txt", folder + "/a/dos.txt") == 0)
            try FileManager.default.removeItem(atPath: folder + "/cache/v1")
            try FileManager.default.removeItem(atPath: folder + "/gone/five.txt")
            #expect(rmdir(folder + "/gone") == 0)
            try FileManager.default.removeItem(atPath: folder + "/a/link")
            try write("6", to: folder + "/a/link")

            listing.update(
                renamedFiles: [
                    folder + "/a/one.txt": folder + "/a/two.txt",
                    folder + "/cache/v10/keep.mdb": folder + "/a/kept.mdb",
                ],
                removed: [folder + "/gone/five.txt", folder + "/gone"], removedTrees: [folder + "/cache/v1"],
                addedFiles: [folder + "/a/dos.txt", folder + "/a/link"],
                addedSymlinks: [folder + "/cache/v10/keep.mdb"])
            expectCurrent(listing, root: folder)
            // What was renamed or added since the walk has no state from it; the rest keep theirs.
            let stamped = zip(listing.files, listing.stamps).compactMap { file, stamp in stamp.map { (file, $0) } }
            #expect(stamped.map(\.0) == [folder + "/b/seven.txt"])
            #expect(stamped.allSatisfy { $1 == FileStamp(path: $0) })
        }
    }
}
