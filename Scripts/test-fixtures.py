#!/usr/bin/env python3
"""usage: test-fixtures.py [<scratch folder>]

Writes the reference values of the unit tests into Tests/DerivedDataPorterTests/Fixtures. They
come from the tools of the selected toolchain, not from ddporter:

  manifest.json          a small build as llbuild is told about it, of a checkout /work/AppA
  signatures.tsv         what llbuild stored for it in its build.db: rule, signature, value in hex
  signatures-moved.tsv   what it stored for the same build of a checkout /work/AppB
  unit-names.tsv         the names clang and the Swift compiler give index units, by output path
  driver-hashes.tsv      the hash the Swift driver records for its arguments, by argument list
  xcode-folders.tsv      the name of the folder Xcode keeps for a project in DerivedData, by project

Run it again after a change of toolchain: a difference in these files is a difference in what
the build systems compute, and the tests then say where ddporter no longer agrees with them.

The paths below /work are names only. The commands allow their inputs to be missing and run
/usr/bin/true. The scratch folder is a new temporary one unless one is given; a given one is
left as it is.

Xcode names a folder after the path of a project, so the projects it is asked about are made at
a place every Mac has, /Users/Shared/ddporter-fixtures, which is removed again. Asking creates
the folder in DerivedData; it is removed as well.
"""

import collections
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURES = os.path.join(ROOT, "Tests", "DerivedDataPorterTests", "Fixtures")

OLD_CHECKOUT = "/work/AppA"
NEW_CHECKOUT = "/work/AppB"
# Packages beside the checkouts whose names begin with a checkout's. They do not move.
BESIDE_OLD = "/work/AppAShared"
BESIDE_NEW = "/work/AppBShared"

# The lengths at which LLVM's hash of a string takes another way.
PROBE_LENGTHS = [1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 100, 127, 128, 129, 191, 192, 193, 255, 256, 257, 400]

# The lengths at which XXH3 takes another way, and some between them.
SHORT_OUTPUT_PATHS = [
    "/a", "/ab", "/a.o", "/ab.o", "/work/ab", "/work/a.o", "/work/main.o", "/work/AppA/abc.o", "/work/AppA/main.o",
]
OUTPUT_PATH_LENGTHS = [
    24, 31, 32, 33, 48, 63, 64, 65, 80, 96, 97, 112, 128, 129, 144, 160, 176, 192, 208, 224, 239, 240, 241, 256,
    300, 512, 1000, 1023, 1024, 1025, 1100, 2100, 4200,
]

# What the Swift driver is asked to do each time, and what it is told besides, list by list.
DRIVER_ARGUMENTS = ["-incremental", "-module-name", "Probe", "-output-file-map", "ofm.json", "-parse-as-library",
                    "-c", "main.swift"]
DRIVER_OPTIONS = [
    [],
    # Options that say nothing about what is compiled: the hash is the one of the list above.
    ["-j4", "-j", "2", "-color-diagnostics", "-diagnostic-style=llvm", "-diagnostic-style", "llvm", "-Llib",
     "-L", "lib", "-lz", "-module-cache-path", "cache", "-strict-concurrency=minimal"],
    # A build for debugging, with the ways an option takes its value.
    ["-Onone", "-g", "-DDEBUG", "-D", "TRACE", "-Iinclude", "-I", "include", "-Fframeworks", "-F", "frameworks",
     "-swift-version", "5", "-enable-testing", "-Xcc", "-DCFLAG=1", "-emit-module", "-emit-module-path",
     "Probe.swiftmodule", "-index-store-path", "store", "-enforce-exclusivity=checked", "-package-name", "probe",
     "-enable-upcoming-feature", "ExistentialAny", "-enable-bare-slash-regex", "-application-extension",
     "-user-module-version", "1.2"],
    ["-I=include"],
    # Several values in one argument.
    ["-sanitize=address"],
    ["-sanitize=address,undefined"],
    # Values that a shell would have to quote, and empty ones.
    ["-I", "include dir"],
    ["-I=include dir"],
    ["-IGröße"],
    ["-Xcc", '-DGREETING="hi there"', "-Xcc", "-DQUOTE='q'", "-Xcc", "-DTILDE=~"],
    ["-I", ""],
    ["-Xcc", ""],
]
DRIVER_FOLDERS = ["include", "include dir", "Größe", "frameworks", "lib", "cache"]

XCODE_ROOT = "/Users/Shared/ddporter-fixtures"
XCODE_PROJECTS = [XCODE_ROOT + "/AppA/AppA.xcodeproj", XCODE_ROOT + "/Another Folder/Tool.xcodeproj"]
# A project with one target that builds nothing.
XCODE_PROJECT = """// !$*UTF8*$!
{
	archiveVersion = 1;
	classes = {
	};
	objectVersion = 56;
	objects = {
		0000000000000000000000A0 = {isa = PBXGroup; children = (); sourceTree = "<group>"; };
		0000000000000000000000B0 = {isa = XCBuildConfiguration; buildSettings = {}; name = Debug; };
		0000000000000000000000B1 = {isa = XCBuildConfiguration; buildSettings = {PRODUCT_NAME = "$(TARGET_NAME)"; }; name = Debug; };
		0000000000000000000000C0 = {isa = XCConfigurationList; buildConfigurations = (0000000000000000000000B0, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
		0000000000000000000000C1 = {isa = XCConfigurationList; buildConfigurations = (0000000000000000000000B1, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
		0000000000000000000000D0 = {isa = PBXProject; buildConfigurationList = 0000000000000000000000C0; compatibilityVersion = "Xcode 14.0"; mainGroup = 0000000000000000000000A0; projectDirPath = ""; projectRoot = ""; targets = (0000000000000000000000E0, ); };
		0000000000000000000000E0 = {isa = PBXAggregateTarget; buildConfigurationList = 0000000000000000000000C1; buildPhases = (); dependencies = (); name = Probe; productName = Probe; };
	};
	rootObject = 0000000000000000000000D0;
}
"""


def tool(name):
    return subprocess.run(["xcrun", "--find", name], check=True, capture_output=True, text=True).stdout.strip()


def shell_signature(arguments, environment):
    """Swift Build's signature of a spawned process without dependency info."""
    data = b"".join(argument.encode() for argument in arguments)
    for key, value in environment.items():
        data += key.encode() + bytes(8) + value.encode() + bytes(8)
    data += b"false"
    return hashlib.md5(data).hexdigest()


def probe_name(length, checkout):
    filler = "abcdefghijklmnopqrstuvwxyz0123456789"
    beginning = "Probe " + checkout + "/" if length >= 24 else "P"
    return (beginning + filler * 12)[:length]


def commands(checkout):
    name = os.path.basename(checkout)
    build = checkout + "/.build/out"
    objects = build + "/Intermediates.noindex/Tool.build/Debug/Tool.build/Objects-normal/arm64"
    target = "target-Tool-PACKAGE-PRODUCT:" + name + "_Tool-SDKROOT:macosx:SDK_VARIANT:macos"
    begin, end = "<" + target + "-begin>", "<" + target + "-end>"
    own_target = "<target-Tool-PACKAGE-TARGET:" + name + ">"
    source = checkout + "/Sources/Tool/main.c"
    object_file = objects + "/main.o"
    product = build + "/Products/Debug/Tool"
    library = BESIDE_OLD + "/.build/out/Products/Debug/libShared.a"
    stale = "<" + target + "-Debug-macosx--arm64-build-headers-stale-file-removal>"

    def phony(inputs, outputs, allow_missing=False):
        command = collections.OrderedDict(tool="phony", inputs=inputs, outputs=outputs)
        if allow_missing:
            command["allow-missing-inputs"] = True
        return command

    def shell(description, inputs, outputs, arguments, environment):
        return collections.OrderedDict([
            ("tool", "shell"), ("description", description), ("inputs", inputs), ("outputs", outputs),
            ("args", arguments), ("env", environment), ("allow-missing-inputs", True),
            ("signature", shell_signature(arguments, environment)),
        ])

    result = collections.OrderedDict()
    result["Gate " + target + "-begin"] = phony([], [begin])
    # The folder's name on its own, where Xcode takes it for the identity of the package.
    result["Gate target-Tool-PACKAGE-TARGET:" + name] = phony([begin], [own_target])
    # The packages beside the checkouts: their paths and their names stay.
    result["Gate target-Shared-PACKAGE-TARGET:AppAShared"] = phony(
        [BESIDE_OLD + "/Sources/Shared/shared.c"], ["<target-Shared-PACKAGE-TARGET:AppAShared>"], allow_missing=True)
    result["Gate target-Other-PACKAGE-TARGET:AppBShared"] = phony(
        [BESIDE_NEW + "/Sources/Other/other.c"], ["<target-Other-PACKAGE-TARGET:AppBShared>"], allow_missing=True)

    compile_description = "CompileC " + object_file + " " + source + " normal arm64 c com.apple.compilers.llvm.clang.1_0.compiler"
    result["P0:" + target + ":Debug:" + compile_description] = shell(
        compile_description,
        [source, checkout + "/Sources/Tool/", BESIDE_OLD + "/Sources/Shared/include/shared.h",
         BESIDE_NEW + "/Sources/Other/include/other.h", begin],
        [object_file],
        ["/usr/bin/true", "-c", source, "-I" + BESIDE_OLD + "/Sources/Shared/include",
         "-I" + BESIDE_NEW + "/Sources/Other/include", "-o", object_file],
        collections.OrderedDict([("LANG", "C"), ("SRCROOT", checkout)]))
    link_description = "Ld " + product + " normal"
    result["P0:" + target + ":Debug:" + link_description] = shell(
        link_description, [object_file, library], [product],
        ["/usr/bin/true", "-o", product, object_file, library], collections.OrderedDict())
    result[stale] = collections.OrderedDict(
        tool="stale-file-removal", expectedOutputs=[object_file, product, library], roots=[build], outputs=[stale])
    result["Gate " + target + "-end"] = phony(
        [product, own_target, "<target-Shared-PACKAGE-TARGET:AppAShared>", "<target-Other-PACKAGE-TARGET:AppBShared>",
         stale],
        [end])
    for length in PROBE_LENGTHS:
        result[probe_name(length, checkout)] = phony([], ["<probe-%d>" % length])
    result["<all>"] = phony([end] + ["<probe-%d>" % length for length in PROBE_LENGTHS], ["<all>"])
    return result


def manifest(checkout, client):
    return collections.OrderedDict([
        ("client", collections.OrderedDict([("name", client), ("version", 0), ("file-system", "device-agnostic")])),
        ("targets", {"": ["<all>"]}),
        ("commands", commands(checkout)),
    ])


def signatures(checkout, scratch):
    """The rules llbuild stores for the build of `checkout`: key, signature, value in hex."""
    folder = os.path.join(scratch, os.path.basename(checkout))
    os.makedirs(folder)
    path = os.path.join(folder, "manifest.json")
    with open(path, "w") as file:
        # Its own tool knows llbuild's build system under another name than Swift Build does.
        json.dump(manifest(checkout, "swift-build"), file)
    built = subprocess.run([tool("swift-build-tool"), "-f", path], capture_output=True, text=True)
    if built.returncode != 0 or "error:" in built.stdout + built.stderr:
        sys.exit("llbuild did not build %s:\n%s%s" % (path, built.stdout, built.stderr))
    database = sqlite3.connect(os.path.join(folder, "build.db"))
    database.text_factory = bytes
    rows = database.execute(
        "SELECT k.key, r.signature, hex(r.value) FROM rule_results r JOIN key_names k ON k.id = r.key_id")
    # The rule for the files below a directory has a key that is no text. It is written in hex.
    result = [(spelled(key), signature, value.decode()) for key, signature, value in sorted(rows)]
    database.close()
    return result


def spelled(key):
    if all(0x20 <= byte < 0x7f for byte in key):
        return key.decode()
    return "hex:" + key.hex()


def output_path(length):
    path = "/work/AppA/build"
    part = 0
    while length - len(path) > 40:
        path += "/objects-%02d" % part
        part += 1
    rest = length - len(path) - 1
    return path + "/" + ("main" + "-x" * rest)[:rest - 2] + ".o"


def unit_name(compiler, source, output, scratch, number):
    """The name the compiler gives the index unit of `output`."""
    store = os.path.join(scratch, "store-%d" % number)
    command = ["xcrun", compiler, "-c", source, "-o", os.path.join(scratch, "out-%d.o" % number),
               "-index-store-path", store, "-index-unit-output-path", output]
    if source.endswith(".swift"):
        command += ["-module-name", "Probe"]
    subprocess.run(command, check=True, capture_output=True)
    name = os.path.basename(output)
    units = [unit for root, _, files in os.walk(store) if os.path.basename(root) == "units" for unit in files]
    found = [unit for unit in units if unit.rsplit("-", 1)[0] == name]
    if len(found) != 1:
        sys.exit("%d units named after %s" % (len(found), output))
    return found[0]


def unit_names(scratch):
    c_source = os.path.join(scratch, "probe.c")
    swift_source = os.path.join(scratch, "probe.swift")
    with open(c_source, "w") as file:
        file.write("int answer(void) { return 42; }\n")
    with open(swift_source, "w") as file:
        file.write("public func answer() -> Int { 42 }\n")
    paths = SHORT_OUTPUT_PATHS + [output_path(length) for length in OUTPUT_PATH_LENGTHS]
    paths.append("/work/AppA/build/Größe/main.o")
    rows = [("clang", path, unit_name("clang", c_source, path, scratch, number))
            for number, path in enumerate(paths)]
    swift_output = "/work/AppA/build/Probe.build/probe.swift.o"
    rows.append(("swiftc", swift_output, unit_name("swiftc", swift_source, swift_output, scratch, len(paths))))
    return rows


def driver_hash(options, scratch, number):
    """The hash the Swift driver records for its arguments: it compiles one file to find out."""
    folder = os.path.join(scratch, "driver-%d" % number)
    for name in DRIVER_FOLDERS:
        os.makedirs(os.path.join(folder, name))
    with open(os.path.join(folder, "main.swift"), "w") as file:
        file.write("public func answer() -> Int { 42 }\n")
    with open(os.path.join(folder, "ofm.json"), "w") as file:
        json.dump({"": {"swift-dependencies": "Probe-master.swiftdeps"},
                   "main.swift": {"object": "main.o", "swift-dependencies": "main.swiftdeps"}}, file)
    # The driver itself, as a build system calls it. swiftc hands over to it with options of its
    # own in front, one of them the driver's path, and those would be in the hash.
    subprocess.run(["xcrun", "swift-driver", "--driver-mode=swiftc"] + DRIVER_ARGUMENTS + options,
                   cwd=folder, check=True, capture_output=True)
    # The record of the build is the file beside the one the output file map names for the module.
    found = set()
    for name in os.listdir(folder):
        if name.endswith(".priors"):
            with open(os.path.join(folder, name), "rb") as file:
                found |= set(re.findall(rb"[0-9a-f]{64}", file.read()))
    if len(found) != 1:
        sys.exit("%d hashes in the build record for %s" % (len(found), options))
    return found.pop().decode()


def xcode_folder(project):
    """The name of the folder Xcode keeps for the project at `project` in its DerivedData location."""
    started = time.time()
    os.makedirs(project)
    with open(os.path.join(project, "project.pbxproj"), "w") as file:
        file.write(XCODE_PROJECT)
    shown = subprocess.run(["xcodebuild", "-project", project, "-scheme", "Probe", "-showBuildSettings"],
                           check=True, capture_output=True, text=True).stdout
    found = re.search(r"^ *BUILD_DIR = (.*)/Build/Products$", shown, re.MULTILINE)
    if not found:
        sys.exit("xcodebuild names no folder in DerivedData for %s" % project)
    folder = found.group(1)
    # Being asked made Xcode create the folder.
    if os.path.isdir(folder) and os.stat(folder).st_birthtime >= started - 1:
        shutil.rmtree(folder)
    return os.path.basename(folder)


def xcode_folders():
    if os.path.exists(XCODE_ROOT):
        sys.exit("%s exists; remove it first" % XCODE_ROOT)
    try:
        return [(project, xcode_folder(project)) for project in XCODE_PROJECTS]
    finally:
        shutil.rmtree(XCODE_ROOT, ignore_errors=True)


def write(name, text):
    with open(os.path.join(FIXTURES, name), "w") as file:
        file.write(text)
    print("wrote", name)


def main():
    os.makedirs(FIXTURES, exist_ok=True)
    temporary = None
    if len(sys.argv) > 1:
        scratch = os.path.abspath(sys.argv[1])
        os.makedirs(scratch)
    else:
        temporary = tempfile.TemporaryDirectory()
        scratch = temporary.name

    write("manifest.json", json.dumps(manifest(OLD_CHECKOUT, "basic"), indent=1) + "\n")
    for name, checkout in (("signatures.tsv", OLD_CHECKOUT), ("signatures-moved.tsv", NEW_CHECKOUT)):
        rows = signatures(checkout, scratch)
        write(name, "".join("%s\t%d\t%s\n" % row for row in rows))
    write("unit-names.tsv", "".join("%s\t%s\t%s\n" % row for row in unit_names(scratch)))
    write("driver-hashes.tsv", "".join(
        "%s\t%s\n" % (driver_hash(options, scratch, number),
                      json.dumps(DRIVER_ARGUMENTS + options, ensure_ascii=False))
        for number, options in enumerate(DRIVER_OPTIONS)))
    write("xcode-folders.tsv", "".join("%s\t%s\n" % row for row in xcode_folders()))
    if temporary is not None:
        temporary.cleanup()


if __name__ == "__main__":
    main()
