import Foundation
import SQLiteSwiftCSQLite
import Testing

@testable import DerivedDataPorter

func bytes(_ string: String) -> [UInt8] {
    _ = watchdog
    return Array(string.utf8)
}

func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

/// On CI, a test run that has not ended after some minutes prints the stack of every thread once,
/// so that a test that hangs shows where it waits before the job's time limit ends it. A run that
/// is merely slow goes on. Started by the first test that uses these helpers.
private let watchdog: Void = {
    guard ProcessInfo.processInfo.environment["CI"] != nil else { return }
    let thread = Thread {
        Thread.sleep(forTimeInterval: 300)
        let sample = Process()
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = ["\(getpid())", "3"]
        sample.standardOutput = FileHandle.standardError
        sample.standardError = FileHandle.standardError
        FileHandle.standardError.write(Data("Test run still going after 300 s; the stacks of its threads:\n".utf8))
        if (try? sample.run()) != nil { sample.waitUntilExit() }
    }
    thread.start()
}()

/// Runs `body` with a new, empty folder and removes the folder afterwards.
///
/// The path is canonical: a relocation resolves the paths it is given, and the tests compare
/// with what it writes.
func withScratchFolder<Result>(_ body: (String) throws -> Result) throws -> Result {
    _ = watchdog
    let folder = canonicalPath(NSTemporaryDirectory()) + "/ddporter-tests-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: folder) }
    return try body(folder)
}

func makeFolder(_ path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
}

/// Writes a file and the folders above it.
func write(_ contents: [UInt8], to path: String) throws {
    try makeFolder((path as NSString).deletingLastPathComponent)
    try Data(contents).write(to: URL(fileURLWithPath: path))
}

func write(_ contents: String, to path: String) throws { try write(bytes(contents), to: path) }

func contents(of path: String) throws -> [UInt8] { [UInt8](try Data(contentsOf: URL(fileURLWithPath: path))) }

func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

/// Expects a listing that the steps kept up to date to list what a new walk through `root` finds.
func expectCurrent(_ listing: TreeListing, root: String, sourceLocation: SourceLocation = #_sourceLocation) {
    let walked = TreeListing(root: root)
    #expect(listing.files.sorted() == walked.files.sorted(), sourceLocation: sourceLocation)
    #expect(listing.symlinks.sorted() == walked.symlinks.sorted(), sourceLocation: sourceLocation)
    #expect(listing.directories.sorted() == walked.directories.sorted(), sourceLocation: sourceLocation)
}

/// What `lstat` says about a file, as far as the tests compare it.
struct FileState: Equatable {
    let inode: UInt64
    let permissions: UInt16
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init(_ path: String) throws {
        var info = stat()
        try #require(lstat(path, &info) == 0, "\(path) does not exist")
        inode = UInt64(info.st_ino)
        permissions = UInt16(info.st_mode & 0o7777)
        size = Int64(info.st_size)
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }

    var modified: [Int] { [modifiedSeconds, modifiedNanoseconds] }
}

/// Gives a file or folder a modification time in the past, down to the nanosecond.
func setModificationTime(of path: String, seconds: Int, nanoseconds: Int = 123_456_789) throws {
    let time = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
    var times = [time, time]
    try #require(utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0)
}

/// Creates a SQLite database and runs the statements in it.
func makeDatabase(at path: String, _ statements: String) throws {
    try makeFolder((path as NSString).deletingLastPathComponent)
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    try #require(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
    try #require(sqlite3_exec(handle, statements, nil, nil, nil) == SQLITE_OK, "\(statements)")
}

/// Runs a tool and waits for it; the test fails if the tool does.
func run(
    _ tool: String, _ arguments: [String], in directory: String? = nil, environment: [String: String] = [:]
) throws {
    let result = try output(of: tool, arguments, in: directory, environment: environment)
    try #require(result.status == 0, "\(tool) \(arguments.joined(separator: " "))\n\(result.errors)")
}

/// Runs a tool and returns how it ended and what it printed. `environment` is added to the
/// environment of the tests.
func output(
    of tool: String, _ arguments: [String], in directory: String? = nil, environment: [String: String] = [:]
) throws -> (status: Int32, output: String, errors: String) {
    try withScratchFolder { folder in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, added in added }
        process.standardInput = FileHandle.nullDevice
        // Into files: a pipe that nobody reads from stops a tool that prints much.
        for (name, keyPath) in [("out", \Process.standardOutput), ("err", \Process.standardError)] {
            try write([], to: folder + "/" + name)
            process[keyPath: keyPath] = try FileHandle(forWritingTo: URL(fileURLWithPath: folder + "/" + name))
        }
        try process.run()
        process.waitUntilExit()
        // A tool that a signal ended did not end well either: the signal's number, below zero.
        let status = process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus
        return (status, text(try contents(of: folder + "/out")), text(try contents(of: folder + "/err")))
    }
}

/// A program that was started and now waits for its input to end. As long as it runs, the system
/// holds on to its signature and to what the pages of its file hash to.
struct WaitingProgram {
    /// A C program that says where its source lies and, given an argument, waits for its input to end.
    static let source = """
        #include <stdio.h>
        #include <unistd.h>
        int main(int count, char **arguments) {
            char byte;
            puts(__FILE__);
            fflush(stdout);
            if (count > 1) read(0, &byte, 1);
            return 0;
        }

        """

    private let process = Process()
    private let input = Pipe()
    /// What it said before it began to wait.
    let said: String

    init(_ program: String) throws {
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = ["wait"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        said = text([UInt8](output.fileHandleForReading.availableData))
    }

    /// Ends its input and waits for it. Returns how it ended, a signal's number below zero.
    @discardableResult
    func finish() -> Int32 {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus
    }
}

/// The tools of the toolchain, for the tests that check against what they write and accept.
enum Toolchain {
    static let isAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun")

    static func clang(_ arguments: [String], in directory: String? = nil) throws {
        try run("/usr/bin/xcrun", ["clang"] + arguments, in: directory)
    }

    /// Whether the compiler accepts these arguments.
    static func clangAccepts(_ arguments: [String]) throws -> Bool {
        try output(of: "/usr/bin/xcrun", ["clang"] + arguments).status == 0
    }

    /// What the compiler reads from a precompiled header or module: its options and the files it was made of.
    static func information(inPrecompiled file: String) throws -> String {
        let result = try output(of: "/usr/bin/xcrun", ["clang", "-module-file-info", file])
        try #require(result.status == 0, "\(result.errors)")
        return result.output + result.errors
    }
}

/// The reference values that `Scripts/test-fixtures.py` writes with the tools of the toolchain.
enum Fixture {
    static func path(_ name: String) throws -> String {
        let folder = try #require(Bundle.module.resourceURL).appendingPathComponent("Fixtures")
        let path = folder.appendingPathComponent(name).path
        try #require(exists(path), "The fixture \(name) is missing")
        return path
    }

    /// The lines of a file of values that tabs separate.
    static func rows(_ name: String) throws -> [[String]] {
        text(try contents(of: try path(name)))
            .split(separator: "\n")
            .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    }

    /// One rule as llbuild keeps it in its database.
    struct Rule: Equatable {
        /// A letter for the kind of rule, `C` for a command and `N` for a node, then its name.
        var key: [UInt8]
        var signature: UInt64
        var value: [UInt8]

        var name: String { text(key) }
    }

    /// The rules of a build in the order of their keys.
    static func rules(_ name: String) throws -> [Rule] {
        try rows(name).map { row in
            try #require(row.count == 3, "\(name): \(row)")
            let signature = try #require(Int64(row[1]), "\(name): \(row[1])")
            // A key that is no text is written in hex.
            let key = row[0].hasPrefix("hex:") ? try hexBytes(String(row[0].dropFirst(4))) : bytes(row[0])
            return Rule(key: key, signature: UInt64(bitPattern: signature), value: try hexBytes(row[2]))
        }
    }

    private static func hexBytes(_ hex: String) throws -> [UInt8] {
        let digits = Array(hex.utf8)
        try #require(digits.count % 2 == 0)
        return try stride(from: 0, to: digits.count, by: 2).map { index in
            try #require(UInt8(text(Array(digits[index..<index + 2])), radix: 16))
        }
    }
}

/// Writes a database with the tables llbuild keeps its rules in, and these rules.
func makeBuildDatabase(at path: String, rules: [Fixture.Rule]) throws {
    try makeDatabase(
        at: path,
        """
        CREATE TABLE info (id INTEGER PRIMARY KEY, version INTEGER, client_version INTEGER, iteration INTEGER);
        CREATE TABLE key_names (id INTEGER PRIMARY KEY, key STRING UNIQUE);
        CREATE TABLE rule_results (
            key_id INTEGER PRIMARY KEY, value BLOB, signature INTEGER, built_at INTEGER, computed_at INTEGER,
            start REAL, end REAL, dependencies BLOB, FOREIGN KEY(key_id) REFERENCES key_names(id));
        CREATE UNIQUE INDEX rule_results_idx ON rule_results (key_id);
        INSERT INTO info VALUES (0, 17, 9, 1);
        """)
    let database = try SQLiteConnection(path: path)
    for (index, rule) in rules.enumerated() {
        let id = SQLiteConnection.Cell.integer(Int64(index + 1))
        // llbuild writes a key as text, also the one that has bytes in it that are no text.
        try database.rows("INSERT INTO key_names VALUES (?1, ?2)", [id, .text(rule.key)])
        try database.rows(
            "INSERT INTO rule_results VALUES (?1, ?2, ?3, 1, 1, 0.5, 0.75, x'')",
            [id, .blob(rule.value), .integer(Int64(bitPattern: rule.signature))])
    }
}

/// The rules in a database of llbuild's, in the order of their keys.
func buildRules(in path: String) throws -> [Fixture.Rule] {
    let rows = try SQLiteConnection(path: path).rows(
        "SELECT k.key, r.signature, r.value FROM rule_results r JOIN key_names k ON k.id = r.key_id")
    return try rows.map { row in
        Fixture.Rule(
            key: row[0].bytes, signature: UInt64(bitPattern: try #require(row[1].integer)), value: row[2].bytes)
    }.sorted { $0.key.lexicographicallyPrecedes($1.key) }
}

/// Writes values in MessagePack, on its own, for the reader to be measured against.
enum Pack {
    static func length(_ count: Int, _ width: Int) -> [UInt8] {
        (0..<width).reversed().map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) }
    }

    /// A string with the shortest header its length allows, or with the header of the given width.
    static func string(_ value: [UInt8], width: Int? = nil) -> [UInt8] {
        switch width ?? (value.count < 32 ? 0 : value.count < 0x100 ? 1 : value.count < 0x1_0000 ? 2 : 4) {
        case 0: return [0xa0 | UInt8(value.count)] + value
        case 1: return [0xd9] + length(value.count, 1) + value
        case 2: return [0xda] + length(value.count, 2) + value
        default: return [0xdb] + length(value.count, 4) + value
        }
    }

    static func string(_ value: String, width: Int? = nil) -> [UInt8] { string(bytes(value), width: width) }

    static func binary(_ value: [UInt8], width: Int? = nil) -> [UInt8] {
        switch width ?? (value.count < 0x100 ? 1 : value.count < 0x1_0000 ? 2 : 4) {
        case 1: return [0xc4] + length(value.count, 1) + value
        case 2: return [0xc5] + length(value.count, 2) + value
        default: return [0xc6] + length(value.count, 4) + value
        }
    }

    /// A list with the shortest header its count allows, or with the header of the given width.
    static func array(_ elements: [[UInt8]], width: Int? = nil) -> [UInt8] {
        let header: [UInt8]
        switch width ?? (elements.count < 16 ? 0 : elements.count < 0x1_0000 ? 2 : 4) {
        case 0: header = [0x90 | UInt8(elements.count)]
        case 2: header = [0xdc] + length(elements.count, 2)
        default: header = [0xdd] + length(elements.count, 4)
        }
        return header + elements.flatMap { $0 }
    }

    /// A map of keys and values, given one after the other.
    static func map(_ members: [[UInt8]], width: Int = 0) -> [UInt8] {
        let header: [UInt8]
        switch width {
        case 0: header = [0x80 | UInt8(members.count / 2)]
        case 2: header = [0xde] + length(members.count / 2, 2)
        default: header = [0xdf] + length(members.count / 2, 4)
        }
        return header + members.flatMap { $0 }
    }
}

/// One task as Swift Build keeps it in its task store, as far as it is read here: what it does,
/// its command line and environment, what else counts for its signature, and what it runs in
/// the build service itself.
func packedTask(
    ruleInfo: [String], arguments: [String], environment: [(String, String)] = [], additional: [UInt8]? = nil,
    action: [UInt8]? = nil
) -> [UInt8] {
    var fields = [[UInt8]](repeating: [0xc0], count: 25)
    fields[0] = Pack.string("payload")
    fields[4] = Pack.array(ruleInfo.map { Pack.string($0) })
    fields[5] = additional.map { Pack.binary($0) } ?? [0xc0]
    // An argument is a kind and its text.
    fields[6] = Pack.array(arguments.map { Pack.array([[0x00], Pack.binary(bytes($0))]) })
    fields[8] = Pack.array([
        Pack.array(environment.map { Pack.string($0.0) }), Pack.array(environment.map { Pack.string($0.1) }),
    ])
    // An action is the number of its kind and its own serialization.
    fields[12] = action.map { Pack.array([[0x2a], $0]) } ?? [0xc0]
    return Pack.array(fields)
}

/// A plan of four tasks for a checkout, as Swift Build writes it for llbuild (the manifest) and
/// for itself (the task store), with the signatures llbuild keeps for it.
struct TaskPlan {
    let checkout: String
    /// A folder beside the checkout that the build reads from and that does not move.
    var shared = "/work/AppAShared"
    /// A folder that exists, for the Swift driver's record.
    var objects = "/objects"
    /// A hash the copy task's action is given in place of its own.
    var copyActionHash: [UInt8]?
    /// What the build is for, as the build request says it.
    var purpose = "launch"
    /// The build folder. If given, the plan has a fifth task, which writes a link file list from
    /// an attachment that this folder keeps.
    var buildFolder: String?

    private var out: String { checkout + "/.build/out" }

    // What each task does, as the build system names it.
    var copyRule: [String] { ["Copy", out + "/Tool.h", checkout + "/Sources/Tool.h"] }
    var compileRule: [String] { ["CompileC", out + "/main.o", checkout + "/Sources/main.c", "normal", "arm64"] }
    var entitlementsRule: [String] { ["ProcessProductPackaging", "", out + "/Tool.xcent"] }
    var driverRule: [String] { ["SwiftDriver Compilation", "Tool", "normal", "arm64"] }

    var copyArguments: [String] { ["builtin-copy", "-v", checkout + "/Sources/Tool.h", out] }
    var compileArguments: [String] {
        [
            "clang", "-fcolor-diagnostics", "-fmessage-length=0", "-index-store-path", checkout + "/.build/index",
            "-I", shared + "/include", "-c", checkout + "/Sources/main.c", "-o", out + "/main.o",
        ]
    }
    var compileEnvironment: [(String, String)] { [("SRCROOT", checkout), ("LANG", "en_US.US-ASCII")] }
    var compileAdditional: [UInt8] { bytes("SDK " + checkout + "/SDKs/Local.sdk 24A1") }
    var entitlementsArguments: [String] { ["builtin-productPackagingUtility", "-o", out + "/Tool.xcent"] }
    var entitlementsEnvironment: [(String, String)] { [("CODESIGN_ROOT", checkout)] }
    var driverArguments: [String] {
        [
            "builtin-Swift-Compilation", "--", "/toolchain/usr/bin/swiftc", "-module-name", "Tool", "-Onone",
            "-I", checkout + "/Sources/include", "-I", shared + "/include", "-incremental",
            "-output-file-map", objects + "/Tool-OutputFileMap.json", "-j8", "-c",
        ]
    }

    /// The copy task's own serialization, with the hash it stores of itself or without it.
    private func copyAction(hash: [UInt8]?) -> [UInt8] {
        Pack.array([
            Pack.string(checkout + "/Sources/Tool.h"), [0x01], Pack.array([hash.map { Pack.string($0) } ?? [0xc0]]),
        ])
    }
    var copyHash: [UInt8] { copyActionHash ?? md5Hex(copyAction(hash: nil)) }
    /// An action that names no path keeps the hash it has, whatever that is.
    let entitlementsHash = bytes("0123456789abcdef0123456789abcdef")

    var linkRule: [String] { ["WriteAuxiliaryFile", out + "/Tool.LinkFileList"] }
    var linkArguments: [String] { ["write-file", out + "/Tool.LinkFileList"] }
    /// What the link file list holds, a path that moves with the checkout.
    var linkFileList: [UInt8] { bytes(out + "/main.o\n") }
    /// Where the build service keeps the contents to write, named by their MD5.
    var attachment: String? {
        buildFolder.map {
            $0 + "/XCBuildData/0123456789abcdef0123456789abcdef.xcbuilddata/attachments/"
                + text(md5Hex(linkFileList))
        }
    }
    /// The write-file task's own serialization: its output, its attachment, and its hash.
    private func linkAction(attachment: [UInt8], hash: [UInt8]?) -> [UInt8] {
        Pack.array([
            Pack.string(out + "/Tool.LinkFileList"), Pack.string(attachment, width: 1),
            Pack.array([hash.map { Pack.string($0) } ?? [0xc0]]),
        ])
    }
    /// Swift Build hashes the action with the attachment's name in place of its path.
    var linkHash: [UInt8] { md5Hex(linkAction(attachment: md5Hex(linkFileList), hash: nil)) }

    var taskStore: [UInt8] {
        let link = attachment.map {
            [
                packedTask(
                    ruleInfo: linkRule, arguments: linkArguments,
                    action: linkAction(attachment: bytes($0), hash: linkHash))
            ]
        }
        return Pack.array(
            [
                packedTask(ruleInfo: copyRule, arguments: copyArguments, action: copyAction(hash: copyHash)),
                packedTask(
                    ruleInfo: compileRule, arguments: compileArguments, environment: compileEnvironment,
                    additional: compileAdditional),
                packedTask(
                    ruleInfo: entitlementsRule, arguments: entitlementsArguments,
                    environment: entitlementsEnvironment,
                    action: Pack.array([Pack.string("entitlements"), Pack.array([Pack.string(entitlementsHash)])])),
                packedTask(ruleInfo: driverRule, arguments: driverArguments),
            ] + (link ?? []))
    }

    /// What Swift Build signs the compile task with: its command line without what only shapes
    /// the compiler's messages, its environment, how it reports dependencies, and the SDK.
    var compileSignature: [UInt8] {
        TaskSignature.shell(
            arguments: ["clang", "-I", shared + "/include", "-c", checkout + "/Sources/main.c", "-o"]
                + [out + "/main.o"],
            environment: compileEnvironment, dependencyPaths: [out + "/main.d"], dependencyStyle: "makefile",
            canSafelyInterrupt: true, additional: compileAdditional)
    }

    var manifest: String {
        func quoted(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "/", with: "\\/") + "\"" }
        func list(_ values: [String]) -> String { "[" + values.map(quoted).joined(separator: ", ") + "]" }
        func command(_ rule: [String], tool: String, inputs: [String], outputs: [String], more: String = "") -> String {
            let description = rule.joined(separator: " ")
            return quoted("P0:target-Tool:" + description) + ": {\"tool\": \"\(tool)\", \"description\": "
                + quoted(description) + ", \"inputs\": " + list(inputs) + ", \"outputs\": " + list(outputs) + more + "}"
        }
        let environment = compileEnvironment.map { quoted($0.0) + ": " + quoted($0.1) }.joined(separator: ", ")
        let compile =
            ", \"args\": " + list(compileArguments) + ", \"env\": {" + environment + "}, \"working-directory\": "
            + quoted(checkout) + ", \"deps\": " + list([out + "/main.d"]) + ", \"deps-style\": \"makefile\""
            + ", \"signature\": \"" + text(compileSignature) + "\""
        return "{\"client\": {\"name\": \"basic\"}, \"commands\": {\n"
            + [
                command(
                    copyRule, tool: "file-copy", inputs: [checkout + "/Sources/Tool.h"], outputs: [out + "/Tool.h"]),
                command(
                    compileRule, tool: "shell", inputs: [checkout + "/Sources/main.c", out + "/Tool.h"],
                    outputs: [out + "/main.o"], more: compile),
                command(
                    entitlementsRule, tool: "process-product-entitlements", inputs: [out + "/main.o"],
                    outputs: [out + "/Tool.xcent"]),
                command(
                    driverRule, tool: "swift-driver-compilation", inputs: [checkout + "/Sources/main.swift"],
                    outputs: [out + "/Tool.swiftmodule"]),
            ].joined(separator: ",\n")
            + (attachment == nil
                ? ""
                : ",\n"
                    + command(
                        linkRule, tool: "auxiliary-file", inputs: [], outputs: [out + "/Tool.LinkFileList"]))
            + "\n}}\n"
    }

    /// The rules llbuild keeps for the first three tasks, the write-file task if there is one,
    /// and what they write. `manifest` is the plan as it is read from its file.
    func rules(_ manifest: BuildManifest) throws -> [Fixture.Rule] {
        let commands = manifest.commands
        try #require(commands.count == (attachment == nil ? 4 : 5))
        let copy = TaskSignature.inProcess(
            actionHash: copyHash, arguments: copyArguments.map(bytes), environment: [], additional: [])
        let entitlements = TaskSignature.inProcess(
            actionHash: entitlementsHash, arguments: entitlementsArguments.map(bytes),
            environment: entitlementsEnvironment.map { (key: bytes($0.0), value: bytes($0.1)) }, additional: [])
        var rules: [Fixture.Rule] = [
            .init(
                key: bytes("C" + commands[0].name),
                signature: LLVMHash.combine(commands[0].externalSignature(), copy), value: [0x0a]),
            .init(
                key: bytes("C" + commands[1].name),
                signature: LLVMHash.combine(commands[1].externalSignature(), compileSignature), value: [0x0a]),
            // This task adds what the build is for.
            .init(
                key: bytes("C" + commands[2].name),
                signature: LLVMHash.combine(commands[2].externalSignature(), entitlements + bytes(purpose)),
                value: [0x0a]),
        ]
        for node in [out + "/Tool.h", out + "/main.o", out + "/Tool.xcent", checkout + "/Sources/main.c"] {
            rules.append(.init(key: bytes("N" + node), signature: manifest.nodeSignature(node), value: [0x08]))
        }
        if attachment != nil {
            let link = TaskSignature.inProcess(
                actionHash: linkHash, arguments: linkArguments.map(bytes), environment: [], additional: [])
            rules.append(
                .init(
                    key: bytes("C" + commands[4].name),
                    signature: LLVMHash.combine(commands[4].externalSignature(), link), value: [0x0a]))
            let node = out + "/Tool.LinkFileList"
            rules.append(.init(key: bytes("N" + node), signature: manifest.nodeSignature(node), value: [0x08]))
        }
        return rules.sorted { $0.key.lexicographicallyPrecedes($1.key) }
    }
}
