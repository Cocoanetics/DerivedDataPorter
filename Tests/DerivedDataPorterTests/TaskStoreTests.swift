import CryptoKit
import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Swift Build's task store")
struct TaskStoreTests {
    private func mapping() throws -> PathMapping {
        let beside = BytePattern.Siblings(ofOld: [bytes("Shared")], ofNew: [bytes("Shared")])
        return try PathMapping(
            pairs: [.init(old: "/work/AppA", new: "/work/AppB", siblings: beside)]
                + PathMapping.packageIdentityPairs(oldFolder: "AppA", newFolder: "AppB", siblings: beside),
            oldFolder: "AppA", newFolder: "AppB")
    }

    /// The plan as its manifest is read back.
    private func manifest(of plan: TaskPlan, in folder: String) throws -> BuildManifest {
        try write(plan.manifest, to: folder + "/plan.json")
        return try BuildManifest(contentsOf: folder + "/plan.json")
    }

    /// The records of a build of `plan` in `folder`; returns the `XCBuildData` directory.
    private func makeBuildData(
        of plan: TaskPlan, in folder: String, withTaskStore: Bool = true
    ) throws -> (buildData: String, rules: [Fixture.Rule]) {
        let buildData = folder + "/XCBuildData"
        let description = buildData + "/0123456789abcdef0123456789abcdef.xcbuilddata"
        try makeFolder(description)
        try write(plan.manifest, to: description + "/manifest.json")
        if withTaskStore { try write(plan.taskStore, to: description + "/task-store.msgpack") }
        let rules = try plan.rules(try manifest(of: plan, in: folder))
        try makeBuildDatabase(at: buildData + "/build.db", rules: rules)
        return (buildData, rules)
    }

    @Test("A task is read with what its signature is made of")
    func reads() throws {
        try withScratchFolder { folder in
            let plan = TaskPlan(checkout: "/work/AppA")
            try write(plan.taskStore, to: folder + "/task-store.msgpack")
            let store = try TaskStore(contentsOf: folder + "/task-store.msgpack")
            #expect(store.tasks.count == 4)
            #expect(
                store.tasks.map(\.ruleInfo) == [
                    plan.copyRule, plan.compileRule, plan.entitlementsRule, plan.driverRule,
                ])
            #expect(
                store.tasks[1].description
                    == "CompileC /work/AppA/.build/out/main.o /work/AppA/Sources/main.c normal arm64")
            #expect(store.byDescription[store.tasks[1].description] == [1])
            #expect(store.tasks[1].arguments.map(text) == plan.compileArguments)
            #expect(store.tasks[1].environment.map { text($0.key) } == ["SRCROOT", "LANG"])
            #expect(store.tasks[1].environment.map { text($0.value) } == ["/work/AppA", "en_US.US-ASCII"])
            #expect(store.tasks[1].additionalSignatureData == plan.compileAdditional)
            #expect(store.tasks[1].action == nil)
            #expect(store.tasks[0].additionalSignatureData.isEmpty && store.tasks[0].environment.isEmpty)

            // The action is its serialization without the number of its kind, and it knows where it stands.
            let action = try #require(store.tasks[0].action)
            #expect(action.elements.count == 3)
            #expect(Array(store.data[action.range]).starts(with: [0x93] + Pack.string("/work/AppA/Sources/Tool.h")))
            let hash = try #require(TaskStore.storedActionHash(in: action))
            #expect(hash.bytes == plan.copyHash)
            #expect(Array(store.data[hash.range]) == Pack.string(plan.copyHash))
            #expect(TaskStore.storedActionHash(in: try PackNode.decode(Pack.array([Pack.string("no hash")]))) == nil)
        }
    }

    @Test("Tasks that are named alike are found together, and another layout is an error")
    func layouts() throws {
        try withScratchFolder { folder in
            let task = packedTask(ruleInfo: ["Copy", "a", "b"], arguments: ["cp"])
            try write(Pack.array([task, task, packedTask(ruleInfo: ["Other"], arguments: [])]), to: folder + "/twice")
            let store = try TaskStore(contentsOf: folder + "/twice")
            #expect(store.byDescription == ["Copy a b": [0, 1], "Other": [2]])

            try write(Pack.array([Pack.array([Pack.string("a task of one field")])]), to: folder + "/other")
            #expect(throws: PorterError.self) { try TaskStore(contentsOf: folder + "/other") }
            try write(Array(Pack.array([task]).dropLast(3)), to: folder + "/cut")
            #expect(throws: PorterError.self) { try TaskStore(contentsOf: folder + "/cut") }
            #expect(throws: (any Error).self) { try TaskStore(contentsOf: folder + "/missing") }
        }
    }

    @Test(
        "The entitlements task is signed for what the build is for, whichever of Swift Build's purposes that is",
        arguments: ["", "<nil>", "launch", "test", "profile", "archive", "something else"])
    func purposes(purpose: String) throws {
        try withScratchFolder { folder in
            var plan = TaskPlan(checkout: "/work/AppA")
            plan.purpose = purpose
            let (buildData, _) = try makeBuildData(of: plan, in: folder)
            var moved = TaskPlan(checkout: "/work/AppB")
            moved.purpose = purpose
            let expected = try moved.rules(try manifest(of: moved, in: folder))
            let mapping = try mapping()
            Relocator.patchTree(at: buildData, mapping: mapping, tally: Tally())

            let outcome = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            let relocated = try buildRules(in: buildData + "/build.db")
            if purpose == "something else" {
                // Not one of them: the task's signature is not understood, and stays.
                #expect(outcome.unexplained.count == 1)
                #expect(outcome.rewritten == 5)
                #expect(zip(relocated, expected).filter { $0.signature != $1.signature }.count == 1)
            } else {
                #expect(outcome.unexplained.isEmpty)
                #expect(relocated == expected)
            }
        }
    }

    @Test("Tasks of the build service and spawned ones are signed again as Swift Build signs them at the new place")
    func relocatesTaskSignatures() throws {
        try withScratchFolder { folder in
            let (buildData, oldRules) = try makeBuildData(of: TaskPlan(checkout: "/work/AppA"), in: folder)
            let moved = TaskPlan(checkout: "/work/AppB")
            let expected = try moved.rules(try manifest(of: moved, in: folder))
            let mapping = try mapping()
            Relocator.patchTree(at: buildData, mapping: mapping, tally: Tally())

            let outcome = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            #expect(outcome.unexplained.isEmpty)
            // The three tasks and the three files they write. A file nothing writes is signed alike anywhere.
            #expect(outcome.rewritten == 6)
            let relocated = try buildRules(in: buildData + "/build.db")
            #expect(relocated == expected)
            #expect(zip(relocated, oldRules).filter { $0.signature != $1.signature }.count == 6)
        }
    }

    @Test("A folder relocated before is signed again for the next place as one relocated once")
    func relocatesTwice() throws {
        try withScratchFolder { folder in
            // The build folder moves along with the checkout, and the attachment with it.
            func plan(_ name: String) -> TaskPlan {
                var plan = TaskPlan(checkout: "/work/" + name)
                plan.buildFolder = folder + "/" + name
                return plan
            }
            let original = plan("AppA")
            let (_, oldRules) = try makeBuildData(of: original, in: folder + "/AppA")
            let attachment = try #require(original.attachment)
            try write(original.linkFileList, to: attachment)
            let moved = plan("AppC")
            let expected = try moved.rules(try manifest(of: moved, in: folder))

            // The first relocation signs the database for AppB, but the manifest keeps the compile
            // task's MD5 of AppA, the task store the actions' hashes of AppA, and the patched
            // attachment the name of its contents at AppA.
            for (old, new) in [("AppA", "AppB"), ("AppB", "AppC")] {
                let beside = BytePattern.Siblings(ofOld: [bytes("Shared")], ofNew: [bytes("Shared")])
                let mapping = try PathMapping(
                    pairs: [
                        .init(old: "/work/" + old, new: "/work/" + new, siblings: beside),
                        .init(old: folder + "/" + old, new: folder + "/" + new),
                    ] + PathMapping.packageIdentityPairs(oldFolder: old, newFolder: new, siblings: beside),
                    oldFolder: old, newFolder: new)
                Relocator.patchTree(at: folder + "/" + old, mapping: mapping, tally: Tally())
                try FileManager.default.moveItem(atPath: folder + "/" + old, toPath: folder + "/" + new)
                let outcome = try SignatureRelocator.relocate(
                    buildData: folder + "/" + new + "/XCBuildData", mapping: mapping)
                #expect(outcome.unexplained.isEmpty)
                #expect(outcome.rewritten == 8)
            }
            let patched = attachment.replacingOccurrences(of: "/AppA/", with: "/AppC/")
            #expect(try contents(of: patched) == moved.linkFileList)
            let relocated = try buildRules(in: folder + "/AppC/XCBuildData/build.db")
            #expect(relocated == expected)
            let link = try #require(relocated.first { $0.name.contains(":WriteAuxiliaryFile ") })
            #expect(!oldRules.contains { $0.signature == link.signature })
        }
    }

    @Test("A task whose action does not hash to what it stores is left as it is")
    func unexplainedAction() throws {
        try withScratchFolder { folder in
            var plan = TaskPlan(checkout: "/work/AppA")
            plan.copyActionHash = bytes("ffffffffffffffffffffffffffffffff")
            let (buildData, oldRules) = try makeBuildData(of: plan, in: folder)
            let mapping = try mapping()
            Relocator.patchTree(at: buildData, mapping: mapping, tally: Tally())
            let outcome = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            #expect(outcome.unexplained == ["file-copy": 1])
            #expect(outcome.rewritten == 5)
            let copy = try #require(oldRules.first { $0.name.contains(":Copy ") })
            let relocated = try buildRules(in: buildData + "/build.db")
            #expect(relocated.first { $0.name.contains(":Copy ") }?.signature == copy.signature)
        }
    }

    @Test("Without the task store only what the manifest explains is signed again")
    func withoutTaskStore() throws {
        try withScratchFolder { folder in
            let (buildData, _) = try makeBuildData(
                of: TaskPlan(checkout: "/work/AppA"), in: folder, withTaskStore: false)
            let mapping = try mapping()
            Relocator.patchTree(at: buildData, mapping: mapping, tally: Tally())
            let outcome = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            // The compile task is signed with something only the task store has.
            #expect(outcome.unexplained == ["file-copy": 1, "process-product-entitlements": 1, "shell": 1])
            #expect(outcome.rewritten == 3)
        }
    }

    @Test("The Swift driver's record gets the hash of the arguments at the new place")
    func relocatesDriverRecords() throws {
        try withScratchFolder { folder in
            let objects = folder + "/Objects-normal/arm64"
            try makeFolder(objects)
            var plan = TaskPlan(checkout: "/work/AppA")
            plan.objects = objects
            var moved = TaskPlan(checkout: "/work/AppB")
            moved.objects = objects
            let oldHash = try #require(SwiftDriverRecord.argumentsHash(Array(plan.driverArguments.dropFirst(3))))
            let newHash = try #require(SwiftDriverRecord.argumentsHash(Array(moved.driverArguments.dropFirst(3))))
            #expect(oldHash != newHash)
            let other = String(repeating: "5", count: 64)
            try write(bytes("priors\u{0}") + bytes(oldHash) + [0, 1, 2], to: objects + "/Tool-master.priors")
            try write(bytes("priors\u{0}") + bytes(other) + [0, 1, 2], to: objects + "/Other-master.priors")
            try setModificationTime(of: objects + "/Tool-master.priors", seconds: 1_700_000_000)
            let before = try FileState(objects + "/Tool-master.priors")

            let (buildData, _) = try makeBuildData(of: plan, in: folder)
            let mapping = try mapping()
            Relocator.patchTree(at: buildData, mapping: mapping, tally: Tally())
            let outcome = SwiftDriverRecord.relocate(buildData: buildData, mapping: mapping)
            #expect(outcome.rewritten == 1)
            // A record that holds another hash was not written by this command line.
            #expect(outcome.unexplained == 1)
            #expect(
                try contents(of: objects + "/Tool-master.priors") == bytes("priors\u{0}") + bytes(newHash) + [0, 1, 2])
            #expect(
                try contents(of: objects + "/Other-master.priors") == bytes("priors\u{0}") + bytes(other) + [0, 1, 2])
            #expect(try FileState(objects + "/Tool-master.priors") == before)

            // Asked again there is nothing to explain: the record holds neither hash of the old paths.
            let again = SwiftDriverRecord.relocate(buildData: buildData, mapping: mapping)
            #expect(again.rewritten == 0)
        }
    }

    @Test("A record is rehashed by whichever plan of the folder wrote it", arguments: [0, 1])
    func relocatesDriverRecordsOfEveryPlan(writer: Int) throws {
        try withScratchFolder { folder in
            let objects = folder + "/Objects-normal/arm64"
            try makeFolder(objects)
            // Two kinds of build in one folder, the second with another folder of headers, as
            // `swift build` has it from pkg-config in another environment. Both name the record.
            func plan(_ checkout: String, include: Int) -> TaskPlan {
                var plan = TaskPlan(checkout: checkout)
                plan.objects = objects
                if include == 1 { plan.shared = "/work/Include" }
                return plan
            }
            let (buildData, _) = try makeBuildData(of: plan("/work/AppA", include: 0), in: folder)
            let second = buildData + "/fedcba9876543210fedcba9876543210.xcbuilddata"
            try makeFolder(second)
            try write(plan("/work/AppA", include: 1).taskStore, to: second + "/task-store.msgpack")
            func hash(_ checkout: String) throws -> String {
                let arguments = plan(checkout, include: writer).driverArguments.dropFirst(3)
                return try #require(SwiftDriverRecord.argumentsHash(Array(arguments)))
            }
            let oldHash = try hash("/work/AppA")
            let newHash = try hash("/work/AppB")
            try write(bytes("priors\u{0}") + bytes(oldHash) + [0, 1, 2], to: objects + "/Tool-master.priors")

            let mapping = try mapping()
            Relocator.patchTree(at: buildData, mapping: mapping, tally: Tally())
            let outcome = SwiftDriverRecord.relocate(buildData: buildData, mapping: mapping)
            #expect(outcome.rewritten == 1)
            #expect(outcome.unexplained == 0)
            #expect(
                try contents(of: objects + "/Tool-master.priors") == bytes("priors\u{0}") + bytes(newHash) + [0, 1, 2])
        }
    }
}

@Suite("Names of tasks that run a plugin's command")
struct CustomTaskNameTests {
    /// The hash Swift Build ends the name of such a task with. Every part is followed by a
    /// number of eight bytes: 0 after an element, 1 after a group.
    private func hash(
        arguments: [String], environment: [(String, String)], directory: String, inputs: [String], outputs: [String]
    ) -> String {
        let element = [UInt8](repeating: 0, count: 8)
        let group: [UInt8] = [1, 0, 0, 0, 0, 0, 0, 0]
        var input: [UInt8] = []
        for argument in arguments { input += bytes(argument) + element }
        input += group
        for (key, value) in environment { input += bytes(key) + element + bytes(value) + element }
        input += group + bytes(directory) + group
        for path in inputs { input += bytes(path) + element }
        input += group
        for path in outputs { input += bytes(path) + element }
        return Insecure.MD5.hash(data: Data(input)).map { String(format: "%02x", $0) }.joined()
    }

    private func generatorHash(_ checkout: String) -> String {
        hash(
            arguments: [checkout + "/tools/generate", "--out", checkout + "/.build/gen"],
            environment: [("TOOL_HOME", checkout + "/tools"), ("LANG", "C")], directory: checkout,
            inputs: [checkout + "/Sources/input.txt"], outputs: [checkout + "/.build/gen/out.swift"])
    }

    private func manifest(_ checkout: String, hash: String, lint: String) -> String {
        """
        {"commands": {
          "P1:target-Tool:CustomTask Generate sources \(hash)": {"tool": "shell",
            "description": "CustomTask Generate sources \(hash)",
            "inputs": ["\(checkout)/Sources/input.txt", "<begin>"], "outputs": ["\(checkout)/.build/gen/out.swift"],
            "args": ["\(checkout)/tools/generate", "--out", "\(checkout)/.build/gen"],
            "env": {"TOOL_HOME": "\(checkout)/tools", "LANG": "C"}, "working-directory": "\(checkout)",
            "signature": "00000000000000000000000000000000"},
          "P1:target-Tool:CustomTask Lint \(lint)": {"tool": "shell", "description": "CustomTask Lint \(lint)",
            "inputs": ["\(checkout)/Sources/input.txt"], "outputs": ["<lint>"], "args": ["\(checkout)/tools/lint"],
            "working-directory": "\(checkout)", "signature": "11111111111111111111111111111111"},
          "P1:target-Tool:CompileC main.o": {"tool": "shell", "description": "CompileC main.o", "args": ["clang"],
            "inputs": [], "outputs": ["\(checkout)/main.o"], "signature": "22222222222222222222222222222222"}
        }}
        """
    }

    @Test("A task gets the name Swift Build gives it at the new place, wherever the name is written")
    func renames() throws {
        try withScratchFolder { folder in
            let oldHash = generatorHash("/work/AppA")
            let newHash = generatorHash("/work/AppB")
            #expect(oldHash != newHash)
            // A hash that does not come out of the command it stands for.
            let lint = String(repeating: "9", count: 32)
            let buildData = folder + "/XCBuildData"
            let description = buildData + "/0123456789abcdef0123456789abcdef.xcbuilddata"
            try makeFolder(description)
            try write(manifest("/work/AppA", hash: oldHash, lint: lint), to: description + "/manifest.json")
            try write(
                Pack.array([Pack.string("CustomTask Generate sources " + oldHash)]),
                to: description + "/task-store.msgpack")
            try write(Pack.array([Pack.string(oldHash), Pack.string(lint)]), to: description + "/description.msgpack")
            try write(bytes(oldHash), to: description + "/untouched.txt")
            try makeBuildDatabase(
                at: buildData + "/build.db",
                rules: [
                    .init(
                        key: bytes("CP1:target-Tool:CustomTask Generate sources " + oldHash), signature: 1,
                        value: [0x0a]),
                    .init(key: bytes("CP1:target-Tool:CustomTask Lint " + lint), signature: 2, value: [0x0a]),
                    .init(key: bytes("N/work/AppA/.build/gen/out.swift"), signature: 3, value: [0x08]),
                ])

            let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB")])
            Relocator.patchTree(at: buildData, mapping: mapping, tally: Tally())
            let (hashes, outcome) = try CustomTaskName.relocate(buildData: buildData, mapping: mapping)
            #expect(outcome.renamed == 1)
            #expect(outcome.unexplained == 1)
            #expect(hashes.map { text($0.old) } == [oldHash])
            #expect(hashes.map { text($0.new) } == [newHash])

            #expect(
                try contents(of: description + "/manifest.json")
                    == bytes(manifest("/work/AppB", hash: newHash, lint: lint)))
            #expect(
                try contents(of: description + "/task-store.msgpack")
                    == Pack.array([Pack.string("CustomTask Generate sources " + newHash)]))
            #expect(
                try contents(of: description + "/description.msgpack")
                    == Pack.array([Pack.string(newHash), Pack.string(lint)]))
            #expect(try contents(of: description + "/untouched.txt") == bytes(oldHash))
            #expect(
                try buildRules(in: buildData + "/build.db").map(\.name) == [
                    "CP1:target-Tool:CustomTask Generate sources " + newHash, "CP1:target-Tool:CustomTask Lint " + lint,
                    "N/work/AppB/.build/gen/out.swift",
                ])
        }
    }

    @Test("A plan without such a task is not even read")
    func nothingToRename() throws {
        try withScratchFolder { folder in
            let description = folder + "/0123456789abcdef0123456789abcdef.xcbuilddata"
            try makeFolder(description)
            // No manifest that could be read as one, and nothing in it that names such a task.
            try write("{\"commands\": {\"broken", to: description + "/manifest.json")
            let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB")])
            let (hashes, outcome) = try CustomTaskName.relocate(buildData: folder, mapping: mapping)
            #expect(hashes.isEmpty)
            #expect(outcome.renamed == 0 && outcome.unexplained == 0)
        }
    }
}
