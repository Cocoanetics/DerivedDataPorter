import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("JSON in the order of the file")
struct OrderedJSONTests {
    private func parse(_ json: String) throws -> OrderedJSON { try OrderedJSON(data: Data(json.utf8)) }

    @Test("An object keeps its members in the order they are written")
    func keepsOrder() throws {
        let json = try parse(
            #"{"zebra": {"b": "1", "a": "2"}, "apple": ["x", "y"], "mango": true, "kiwi": 12.5, "fig": null}"#)
        #expect(json.members.map(\.key) == ["zebra", "apple", "mango", "kiwi", "fig"])
        #expect(json["zebra"]?.members.map(\.key) == ["b", "a"])
        #expect(json["zebra"]?["a"]?.string == "2")
        #expect(json["apple"]?.strings == ["x", "y"])
        #expect(json["mango"]?.isTrue == true)
        #expect(json["kiwi"]?.isTrue == false)
        #expect(json["kiwi"]?.string == nil)
        #expect(json["fig"]?.isTrue == false)
        #expect(json["missing"] == nil)
        // A list has no members and an object is no list of strings.
        #expect(json["apple"]?["x"] == nil)
        #expect(json["apple"]?.members.isEmpty == true)
        #expect(json.strings.isEmpty)
    }

    @Test("The escapes in a string are resolved")
    func resolvesEscapes() throws {
        let json = try parse(#"{"a\/b": "\/work\/AppA \"quoted\" \\ ä\n", "plain": "Größe"}"#)
        #expect(json.members.map(\.key) == ["a/b", "plain"])
        #expect(json["a/b"]?.string == "/work/AppA \"quoted\" \\ ä\n")
        #expect(json["plain"]?.string == "Größe")
    }

    @Test("Space between the parts does not matter, and a list can be empty")
    func skipsSpace() throws {
        let json = try parse(" {\n\t\"a\" : [ ] ,\r\n \"b\":{ }, \"c\":[ \"x\" , 1 , \"y\" ] } ")
        #expect(json.members.map(\.key) == ["a", "b", "c"])
        #expect(json["a"]?.strings == [])
        #expect(json["b"]?.members.isEmpty == true)
        // What is no string in a list of strings is left out.
        #expect(json["c"]?.strings == ["x", "y"])
    }

    @Test(
        "What is cut off or malformed is an error",
        arguments: [
            "", "{", "{\"a\"", "{\"a\":", "{\"a\": \"b\"", "{\"a\": \"b\",", "[", "[\"a\"", "[\"a\",", "\"abc",
            "\"abc\\",
            "{\"a\" \"b\"}", "{1: 2}", "{\"a\": \"b\" \"c\": \"d\"}", "[\"a\" \"b\"]",
        ])
    func refusesMalformed(json: String) {
        #expect(throws: PorterError.self) { try OrderedJSON(data: Data(json.utf8)) }
    }
}

@Suite("llbuild's manifest")
struct BuildManifestTests {
    private let json = #"""
        {"client": {"name": "basic"}, "commands": {
          "<all>": {"tool": "phony", "inputs": ["\/b\/Tool"], "outputs": ["<all>"]},
          "P0:compile": {"tool": "shell", "description": "CompileC \/b\/main.o", "inputs": ["\/w\/main.c", "<begin>"],
             "outputs": ["\/b\/main.o", "\/b\/main.d"], "args": ["clang", "-c", "\/w\/main.c"],
             "env": {"ZETA": "1", "ALPHA": "\/w"}, "working-directory": "\/w", "deps": "\/b\/main.d",
             "deps-style": "makefile", "can-safely-interrupt": false, "allow-missing-inputs": true,
             "always-out-of-date": true, "signature": "0123456789abcdef0123456789abcdef"},
          "P0:link": {"tool": "shell", "inputs": ["\/b\/main.o"], "outputs": ["\/b\/Tool", "\/b\/main.o"],
             "args": ["ld"], "deps": ["\/b\/a.dat", "\/b\/b.dat"], "allow-modified-outputs": true}
        }}
        """#

    private func manifest() throws -> BuildManifest {
        try withScratchFolder { folder in
            try write(json, to: folder + "/manifest.json")
            return try BuildManifest(contentsOf: folder + "/manifest.json")
        }
    }

    @Test("Every command is read with what its signature is made of, in the order of the file")
    func readsCommands() throws {
        let manifest = try manifest()
        #expect(manifest.commands.map(\.name) == ["<all>", "P0:compile", "P0:link"])
        #expect(manifest.commands.map(\.tool) == ["phony", "shell", "shell"])

        let compile = manifest.commands[1]
        #expect(compile.description == "CompileC /b/main.o")
        #expect(compile.inputs == ["/w/main.c", "<begin>"])
        #expect(compile.outputs == ["/b/main.o", "/b/main.d"])
        #expect(compile.arguments == ["clang", "-c", "/w/main.c"])
        #expect(compile.environment.map(\.0) == ["ZETA", "ALPHA"])
        #expect(compile.environment.map(\.1) == ["1", "/w"])
        #expect(compile.workingDirectory == "/w")
        #expect(compile.dependencyPaths == ["/b/main.d"])
        #expect(compile.dependencyStyle == "makefile")
        #expect(!compile.canSafelyInterrupt)
        #expect(compile.allowMissingInputs && compile.alwaysOutOfDate && !compile.allowModifiedOutputs)
        #expect(compile.signature == "0123456789abcdef0123456789abcdef")

        // What a command does not say has its default.
        let link = manifest.commands[2]
        #expect(link.description.isEmpty && link.environment.isEmpty && link.workingDirectory.isEmpty)
        #expect(link.dependencyPaths == ["/b/a.dat", "/b/b.dat"])
        #expect(link.dependencyStyle == nil)
        #expect(link.canSafelyInterrupt)
        #expect(!link.allowMissingInputs && !link.alwaysOutOfDate && link.allowModifiedOutputs)
        #expect(link.signature == nil)
        #expect(manifest.commands[0].arguments.isEmpty)
    }

    @Test("A node knows the commands that produce it, in the order of the file")
    func producers() throws {
        let manifest = try manifest()
        #expect(
            manifest.producers == [
                "<all>": ["<all>"], "/b/main.o": ["P0:compile", "P0:link"], "/b/main.d": ["P0:compile"],
                "/b/Tool": ["P0:link"],
            ])
        // A file that nothing produces, a directory, and a node that is no file.
        let file = LLVMHash.combine(0, false)
        let other = LLVMHash.combine(0, true)
        #expect(file != other)
        #expect(manifest.nodeSignature("/w/main.c") == file)
        #expect(manifest.nodeSignature("/w/Sources/") == other)
        #expect(manifest.nodeSignature("<begin>") == other)
        #expect(
            manifest.nodeSignature("/b/main.o")
                == LLVMHash.combine(LLVMHash.combine(file, bytes("P0:compile")), bytes("P0:link")))
        #expect(manifest.nodeSignature("<all>") == LLVMHash.combine(other, bytes("<all>")))
    }

    @Test("A command's signature depends on its name, its inputs and outputs, and three settings")
    func externalSignature() throws {
        func signature(_ change: (inout String) -> Void) throws -> UInt64 {
            var json = #"{"commands": {"NAME": {"tool": "phony", "inputs": ["in"], "outputs": ["out"]FLAGS}}}"#
            change(&json)
            json = json.replacingOccurrences(of: "FLAGS", with: "")
            return try withScratchFolder { folder in
                try write(json, to: folder + "/manifest.json")
                return try BuildManifest(contentsOf: folder + "/manifest.json").commands[0].externalSignature()
            }
        }
        let plain = try signature { _ in }
        let variants = try [
            signature { $0 = $0.replacingOccurrences(of: "NAME", with: "OTHER") },
            signature { $0 = $0.replacingOccurrences(of: "[\"in\"]", with: "[\"in2\"]") },
            signature { $0 = $0.replacingOccurrences(of: "[\"in\"]", with: "[]") },
            signature { $0 = $0.replacingOccurrences(of: "[\"out\"]", with: "[\"out\", \"out2\"]") },
            signature { $0 = $0.replacingOccurrences(of: "FLAGS", with: ", \"allow-missing-inputs\": true") },
            signature { $0 = $0.replacingOccurrences(of: "FLAGS", with: ", \"allow-modified-outputs\": true") },
            signature { $0 = $0.replacingOccurrences(of: "FLAGS", with: ", \"always-out-of-date\": true") },
        ]
        #expect(Set(variants + [plain]).count == 8)
        // What a tool is told besides does not count here.
        #expect(try signature { $0 = $0.replacingOccurrences(of: "FLAGS", with: ", \"args\": [\"x\"]") } == plain)
        #expect(try signature { $0 = $0.replacingOccurrences(of: "phony", with: "shell") } == plain)
    }

    @Test("Every name of a manifest can be passed through a replacement")
    func mapped() throws {
        let manifest = try manifest().mapped { $0.replacingOccurrences(of: "/w", with: "/x") }
        let compile = manifest.commands[1]
        #expect(compile.inputs == ["/x/main.c", "<begin>"])
        #expect(compile.arguments == ["clang", "-c", "/x/main.c"])
        #expect(compile.environment.map(\.1) == ["1", "/x"])
        #expect(compile.workingDirectory == "/x")
        #expect(compile.outputs == ["/b/main.o", "/b/main.d"])
        #expect(manifest.producers["/b/main.o"] == ["P0:compile", "P0:link"])

        let renamed = try self.manifest().mapped { $0.replacingOccurrences(of: "P0:", with: "P1:") }
        #expect(renamed.commands.map(\.name) == ["<all>", "P1:compile", "P1:link"])
        #expect(renamed.producers["/b/main.o"] == ["P1:compile", "P1:link"])
    }

    @Test("A manifest that is missing or cut off is an error")
    func refusesBrokenManifests() throws {
        try withScratchFolder { folder in
            #expect(throws: (any Error).self) { try BuildManifest(contentsOf: folder + "/missing.json") }
            try write(String(json.prefix(200)), to: folder + "/manifest.json")
            #expect(throws: PorterError.self) { try BuildManifest(contentsOf: folder + "/manifest.json") }
            // A file without commands has none.
            try write("{}", to: folder + "/empty.json")
            #expect(try BuildManifest(contentsOf: folder + "/empty.json").commands.isEmpty)
        }
    }

    @Test("The manifest of the reference build is read whole")
    func readsReferenceManifest() throws {
        let manifest = try BuildManifest(contentsOf: try Fixture.path("manifest.json"))
        #expect(manifest.commands.count == 36)
        #expect(manifest.commands.last?.name == "<all>")
        let compile = try #require(manifest.commands.first { $0.name.contains(":CompileC ") })
        #expect(compile.environment.map(\.0) == ["LANG", "SRCROOT"])
        #expect(compile.inputs.contains("/work/AppA/Sources/Tool/"))
        #expect(compile.signature?.utf8.count == 32)
    }
}
