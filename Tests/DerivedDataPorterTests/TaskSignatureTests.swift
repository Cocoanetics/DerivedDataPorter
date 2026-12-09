import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Swift Build's task signatures")
struct TaskSignatureTests {
    private let zeros = [UInt8](repeating: 0, count: 8)

    private func strings(_ arguments: [[UInt8]]) -> [String] { arguments.map(text) }

    @Test("A spawned process is signed over its arguments, its environment and how it reports dependencies")
    func shell() {
        let environment = [("B", "2"), ("A", "1")]
        let plain = TaskSignature.shell(
            arguments: ["clang", "-c", "main.c"], environment: environment, dependencyPaths: ["main.d"],
            dependencyStyle: nil, canSafelyInterrupt: true, additional: [])
        // The arguments run together, the environment in its order, and "false" for a task that may be interrupted.
        let input =
            bytes("clang-cmain.c") + bytes("B") + zeros + bytes("2") + zeros + bytes("A") + zeros + bytes("1") + zeros
        #expect(plain == md5Hex(input + bytes("false")))

        let withDependencies = TaskSignature.shell(
            arguments: ["clang", "-c", "main.c"], environment: environment, dependencyPaths: ["main.d", "other.d"],
            dependencyStyle: "makefile", canSafelyInterrupt: false, additional: bytes("extra"))
        #expect(withDependencies == md5Hex(input + bytes("main.dother.dmakefile") + bytes("true") + bytes("extra")))
        #expect(plain.count == 32)
    }

    @Test("A task that runs inside the build service is signed over the hash of what it does first")
    func inProcess() {
        let digest = TaskSignature.inProcess(
            actionHash: bytes("0123456789abcdef0123456789abcdef"), arguments: [bytes("builtin-copy"), bytes("/a b")],
            environment: [(key: bytes("K"), value: bytes("V"))], additional: [0x01, 0x02])
        let input =
            bytes("0123456789abcdef0123456789abcdef") + bytes("builtin-copy") + zeros + bytes("/a b") + zeros
            + bytes("K") + zeros + bytes("V") + zeros + [0x01, 0x02]
        #expect(digest == md5Hex(input))
    }

    @Test("The Swift compiler's arguments are signed without those that cannot change what it writes")
    func swiftArguments() {
        let arguments = [
            "swiftc", "-v", "-module-name", "Tool", "-index-store-path", "/b/Index", "-diagnostic-style=llvm",
            "-index-unit-output-path", "/Tool/main.o", "-Onone", "main.swift",
        ]
        #expect(
            strings(TaskSignature.withoutOutputAgnosticArguments(arguments.map(bytes))) == [
                "swiftc", "-module-name", "Tool", "-Onone", "main.swift",
            ])
        #expect(TaskSignature.withoutOutputAgnosticArguments([]).isEmpty)
    }

    @Test("The C compiler's arguments are signed without those that only shape its messages")
    func clangArguments() {
        let arguments = [
            "clang", "-fcolor-diagnostics", "-fmessage-length=80", "-fdiagnostics-show-note-include-stack",
            "-fmacro-backtrace-limit=0", "-index-store-path", "/b/Index", "-fbuild-session-timestamp=1700000000",
            "-fmodules-validate-once-per-build-session", "-index-unit-output-path", "/Tool/main.o", "-O0", "-c",
            "main.c", "-fno-color-diagnostics",
        ]
        #expect(
            strings(TaskSignature.withoutClangOutputAgnosticArguments(arguments.map(bytes))) == [
                "clang", "-O0", "-c", "main.c",
            ])
        // The Swift compiler's list is another one.
        #expect(
            strings(TaskSignature.withoutOutputAgnosticArguments(arguments.map(bytes))).contains("-fmessage-length=80"))
    }
}

@Suite("The Swift driver's build record")
struct SwiftDriverRecordTests {
    @Test("The hash of the arguments is the one the Swift driver records")
    func argumentsHash() throws {
        let rows = try Fixture.rows("driver-hashes.tsv")
        try #require(rows.count >= 10)
        for row in rows {
            try #require(row.count == 2)
            let arguments = try #require(try JSONSerialization.jsonObject(with: Data(row[1].utf8)) as? [String])
            #expect(SwiftDriverRecord.argumentsHash(arguments) == row[0], "\(arguments.dropFirst(8))")
        }
        // The second list only adds options that say nothing about what is compiled.
        #expect(rows[0][0] == rows[1][0])
        #expect(Set(rows.map { $0[0] }).count == rows.count - 1)
    }

    @Test("An option that is not known, or that lacks its value, gives no hash")
    func unknownOptions() {
        #expect(SwiftDriverRecord.argumentsHash(["-module-name", "Tool", "-no-such-option"]) == nil)
        #expect(SwiftDriverRecord.argumentsHash(["-module-name"]) == nil)
        #expect(SwiftDriverRecord.argumentsHash(["-Onone", "-I"]) == nil)
        // Files to compile and a lone dash are no options.
        #expect(
            SwiftDriverRecord.argumentsHash(["-Onone", "main.swift", "-", "@files.txt"])
                == SwiftDriverRecord.argumentsHash(["-Onone"]))
        #expect(SwiftDriverRecord.argumentsHash([]) != SwiftDriverRecord.argumentsHash(["-Onone"]))
    }
}
