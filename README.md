> [!WARNING]
> **EXPERIMENTAL.** DerivedDataPorter relies on undocumented build formats. Its library API
> and CLI may change without notice, and compatibility with other toolchain versions is not
> guaranteed. It rewrites build artifacts and adjusts modification times in the destination
> checkout—read what a command does before running it. Issues and findings are welcome;
> compatibility promises are not implied.

# DerivedDataPorter

`ddporter` makes the Xcode build data of one checkout usable from another. It clones a
DerivedData folder copy-on-write and rewrites every path, signature and hash that ties it to
its origin, so that a new git worktree starts with an incremental build and a warm index
instead of a clean build.

| MissionControl (1,015 Swift files, ten package dependencies) | `swift build` | `xcodebuild` |
| --- | --- | --- |
| Build from nothing | 223 s | 198 s |
| `ddporter relocate`, once for both | 63 s | |
| First build in the new checkout | 24 s | 34 s |
| Every build after it, as in the original checkout | 9 s | 24 s |
| First edit of a function body, new checkout / original | 16 s / 17 s | 27 s / 29 s |

The first `swift build` compiles and links nothing. Of its 24 s, 10 s are SwiftPM compiling the
package manifests, which it does for every folder and shell environment it has not built in, in
the original checkout as well, and 5 s are planning the build. The first Xcode build compiled
nothing either in this run and in one later relocation; in three others it compiled one or two
package dependencies again, which took 3 s more. [Docs/How-It-Works.md](Docs/How-It-Works.md)
says why.

Tested with Xcode 27.2 on eight projects, see [Docs/Results.md](Docs/Results.md). This is an
experiment, not a supported tool: it relies on undocumented formats, and it reports what it
cannot reproduce rather than guessing.

## Requirements

- macOS 14 or later, APFS (other file systems work, but copy instead of clone).
- **Equal path lengths.** The new checkout path must be exactly as long as the old one, and
  the same holds for the two build folders. Paths are replaced inside binary files.
- **Checkout folder names that can be told apart from code.** For a root Swift package the
  folder name is its identity and its Swift package name, which is compiled into its modules.
  Use numbered slots of equal length, seed included (`pool/App-agent-01`, `pool/App-agent-02`:
  at least ten bytes, with a letter and a digit), or the same name under different parents
  (`pool/a/App`, `pool/b/App`). With names like `main` and `wt1` the package's own Swift
  targets compile again. The build folder may be inside the checkout (`<checkout>/.build`) or
  anywhere else.
- **The toolchain that built the folder.** One step runs the Swift compiler named in the build
  records, see [Docs/Modules.md](Docs/Modules.md).

## Build

```
swift build -c release
```

## Usage

```
ddporter relocate --from-worktree <A> --to-worktree <B> \
                  --from-derived-data <DD-A> --to-derived-data <DD-B>
```

`<DD-B>` must not exist yet.

For `swift build` and `swift test` the build folder is the scratch folder (`.build`, or what
`--scratch-path` names), and the options can be spelled accordingly:

```
ddporter relocate --from-worktree <A> --to-worktree <B> \
                  --from-scratch-path <A>/.build --to-scratch-path <B>/.build
```

Both use the same build engine since Swift 6.4 made it the default for `swift build`. The
deprecated `--build-system native` is not supported.

| Option | Effect |
| --- | --- |
| `--in-place` | `<DD-B>` already exists as a copy of `<DD-A>`; only patch it. Signed programs and libraries in it may have run and are replaced by patched clones, see [Docs/How-It-Works.md](Docs/How-It-Works.md#code-signatures) |
| `--no-source-times` | Do not align modification times in checkout B with A |
| `--keep-logs` | Keep the build logs, which cannot be patched |
| `--skip-modules` | Run no compiler; the first edit of a target then recompiles every target that imports it |
| `--from-other <path>` `--to-other <path>` | One more path the build folder names that differs for the new checkout, such as the second folder Xcode.app keeps for a package, see [Docs/Index.md](Docs/Index.md). Repeatable |
| `--scan-index <file>` | Read a seed index written with `--prepare-index-only`: only the files and the places in them it recorded are looked at, see [Docs/SeedScanIndex.md](Docs/SeedScanIndex.md) |
| `--verify-all` | Read every patched file in full when checking for leftover paths, not only around the places a path may begin |
| `--json` | Print the report as one JSON object on standard output (`version`, `isComplete`, `leftovers`, the durations and `steps`, `scannedBytes`, `patchedFiles`, `indexedFiles`, `recordedFiles`, `notes`, `summary`); also with `--prepare-index-only`, which has the same keys with empty lists and zeros |
| `--progress-json` | Print each step's progress on standard error, one `{"step","done","total"}` object a line; `total` is left out on the line that begins a step. After an error, a plain-text `Error: …` line follows |
| `--max-workers <n>` | Use at most this many scan workers, the calling thread included |
| `--control-stdin` | Read changes while the relocation runs from standard input, one a line: `max-workers <n>`, or `raise <qos>` with `utility`, `default`, `user-initiated` or `user-interactive` |

`relocate` exits with 0 when no file mentions an old path any more, 2 when some still do (the
report's `leftovers`), 64 when the options are wrong, 1 after any other error and 143 after
SIGTERM. SIGTERM stops the relocation between files and ends the compilers it started; the
half-patched destination is left for the caller to remove. A SIGTERM that comes once the
relocation is done changes nothing: the report is printed in full and the status is 0 or 2. One
that comes before the tool has begun to listen for it ends the process by the signal itself.

A folder beside the checkout or the build folder whose name begins with theirs, `AppAShared`
beside `AppA`, is taken not to have moved: its paths stay as they are, see
[Docs/How-It-Works.md](Docs/How-It-Works.md#a-folder-beside-a-moved-one).

The command prints what it did, here for a package that was built and tested with code
coverage:

```
clone        386 ms
patch        13361 ms  9065 of 27884 files, 2071352 replacements, 0 symlinks, 1 SQLite databases, 14 code signatures, 13 debug name tables
signatures   5762 rule signatures recomputed; not reproducible: 7 info-plist-processor
swift driver 73 build records rehashed
modules      6 of 73 Swift modules emitted again, 0 unchanged, 66 precompiled modules renamed; not needed: 60 of dependencies, 7 that no target imports
plugins      5 compile records rehashed, 2 build commands renamed
index        138 units renamed, 200 further names of module units, 0 not re-derivable, 0 derived databases and 2164 of 2164 cached modules dropped
directories  4230 modification times restored
source times 486 aligned, 1 differing, 0 only in new worktree, git index refreshed
leftovers    0 files still mention an old path
coverage     14073 lists of source files rewritten in 1680 files; 3 profiles left as they are
  note: differs: .swiftpm/xcode/package.xcworkspace/xcuserdata/…/UserInterfaceState.xcuserstate
timing       caches 380 ms, files 7011 ms, source times 169 ms, plugins 274 ms, signatures 709 ms, swift driver 157 ms, modules: planning 2157 ms, modules: emitting 1662 ms, modules: placing 208 ms, index 321 ms, directories 243 ms, leftovers 1356 ms
total        15103 ms
```

"Not reproducible" means a stored value could not be explained by a known formula. It is left
unchanged and the affected task runs again. Modules the module step left alone are listed with a
reason, see [Docs/Modules.md](Docs/Modules.md).

A file of the new checkout that differs from the original keeps its time, is named in a note
and is what the next build compiles. Two rows appear only where they apply:

- `coverage`, for a folder that was built with code coverage. Coverage data lists source files
  in compressed form; the lists are written again with the new paths, so that a coverage
  report names the files where they are now. Profiles of test runs are left as they are and
  keep fitting. Functions that are private to a file keep the old path in front of their name
  in listings by function, until the file is compiled again.
- `headers`, for a project with a prefix header: the folders of its precompiled forms get the
  numbers of the new place.

[Docs/How-It-Works.md](Docs/How-It-Works.md) describes both.

The first build in the new checkout plans the build once more and runs a few tasks that write
nothing new. [Docs/How-It-Works.md](Docs/How-It-Works.md) says what those tasks are, and what
`swift build` does on its own whenever its environment changes.
[Seeding a worktree](#seeding-a-worktree) keeps that build away from whoever uses the checkout
first.

Other commands: `ddporter check --path <old path> … <folder>` lists files that still mention a
path or something below it, also where a precompiled module packs it; `ddporter unit-name <output path>` prints an
index-store unit name; and `ddporter xcode-suffix <path>` prints the letters that end the name
of the folder Xcode.app keeps for a project, so that a relocated folder can be put where Xcode
will look for it.

`relocate` changes modification times of files and directories in checkout B (unless
`--no-source-times`): everything identical to A gets A's times, and git's index in B is
refreshed so that git does not take those files for modified.

## Seeding a worktree

Three steps give a new worktree a build folder that behaves like one it built itself:

1. Keep one checkout as the seed. It is built completely, with the commands the worktrees will
   use, and nothing builds in it while it is copied.
2. `ddporter relocate` from the seed to the new worktree.
3. Build once in the new worktree, with those commands, before anyone works in it.

Step 3 is an incremental build. It makes the plan for the new place and compiles what the
worktree's sources differ in from the seed's. The build after it starts as it does in a checkout
that compiled everything itself. MissionControl, with one file edited and one added since the
seed was built:

| | `swift build --build-tests` | `xcodebuild` |
| --- | --- | --- |
| Step 2 | 63 s, once for both | |
| Step 3 | 103 s | 51 s |
| The same change built in the seed, for comparison | 76 s | 51 s |
| The next build in the worktree, nothing to do | 9.4 s | 24.3 s |
| The next build in the seed, nothing to do | 9.0 s | 24.4 s |

With equal sources step 3 takes 24 s and 34 s, the first build of the table at the top. From
nothing the two builds take 223 s and 198 s.

- Every kind of build has a plan of its own: `swift build`, `swift build --build-tests`,
  `swift test` and each Xcode scheme. Run each kind the worktree will see.
  `swift test --skip-build` builds nothing.
- The build folder is copied whole. A file in it by which another tool remembers that the folder
  was built is in the copy as well.

[Docs/Results.md](Docs/Results.md) has what step 3 compiled.

## As a library

The package also offers everything the command does as a library, `DerivedDataPorter`, which
uses Foundation and CryptoKit, plus vendored SQLite through `SQLiteSwiftCSQLite`
(CSQLite 3.50.4). Sharing this C module with SQLiteKit consumers avoids mixing
the system and vendored SQLite headers:

```swift
.package(url: "<this repository>", branch: "main")
// target dependency: .product(name: "DerivedDataPorter", package: "DerivedDataPorter")
```

```swift
import DerivedDataPorter

let report = try Relocation(
    oldWorktree: seed, newWorktree: checkout,
    oldBuildFolder: seed + "/.build", newBuildFolder: checkout + "/.build"
).run()

report.isComplete           // no file mentions an old path any more
report.tasksThatRunAgain    // ["info-plist-processor": 7], by tool
print(report.summary)       // the table the command prints
```

`run()` blocks and uses all cores, so call it off the main actor. It throws a `PorterError`
when the paths differ in length, the destination exists or the folder cannot be copied; remove
the new build folder then and build from nothing. `run(isCancelled:progress:)` stops a relocation
between steps and files and throws `CancellationError`, which leaves the new build folder to be
removed the same way; `progress` is told each step and, for the steps that go through files, how
many of them are done. `otherFolders:` takes the pairs of
`--from-other` and `--to-other`. `BuildFolder.files(in:mentioning:)` is the `check` command,
`BuildFolder.xcodeFolderSuffix(forPath:)` the `xcode-suffix` command.

For a relocation whose urgency changes, create a fresh `RelocationPriority(qos: .background,
maximumWorkers: 2)` and pass it to `run(priority:)`. Another thread can call
`priority.raise(to: .userInitiated)` or set `priority.maximumWorkers` while the run is active.
QoS only rises; the worker cap can rise or fall, includes the calling thread, and uses the
shared limit when nil. Changes apply before new chunks; chunks already running finish first.
The handle ignores changes after the run returns or throws, and the calling thread's original
QoS is restored. Without a handle, helpers keep taking the caller's QoS and sharing the existing
process-wide worker limit.

## Documentation

| | |
| --- | --- |
| [How it works](Docs/How-It-Works.md) | The steps of a relocation and why each exists |
| [Signatures](Docs/Signatures.md) | The hashes the build system derives from paths |
| [Modules](Docs/Modules.md) | Module names, the module step, the compilation cache alternative |
| [Index](Docs/Index.md) | Index store, IndexStoreDB, sourcekit-lsp, Xcode.app |
| [Results](Docs/Results.md) | Measurements, an audit against builds from nothing, and what is untested |
| [Investigation notes](Docs/Investigation-Notes.md) | Pitfalls and techniques |

## Development

`ddporter --version` prints the package's release version. Its single source is
`PorterVersion.current` in `Sources/DerivedDataPorter/PorterVersion.swift`. To prepare a release,
update and commit that value, then run `Scripts/tag-release.sh <major.minor.patch>` with the
intended version (without a `v` prefix). The script checks the version in the commit being
tagged and refuses a mismatch before creating a local annotated tag; it does not push.
Use this helper instead of creating release tags directly. CI also checks published tags
against the built tool's version as a backstop, but that check happens after publication
and cannot prevent a mismatched tag from becoming available to SwiftPM.

```
swift test                 # the unit tests, a second or two
Scripts/lint.sh            # swift-format and SwiftLint, both strict
Scripts/lint.sh --fix      # let both rewrite what they can, then lint
Scripts/install-hooks.sh   # once per clone: the same for the files of each commit
```

`swift format`, which comes with the toolchain, lays the code out as `.swift-format` says.
[SwiftLint](https://github.com/realm/SwiftLint) (`brew install swiftlint`) looks at the rest;
`.swiftlint.yml` says where its rules were changed and why. On GitHub every pull request is
built and tested on macOS and checked for its formatting (`.github/workflows/swift.yml`), and
linted with the SwiftLint version that `.swiftlint-version` names
(`.github/workflows/swiftlint.yml`).

The tests in `Tests/DerivedDataPorterTests` check the library against what the tools themselves
compute, in three ways:

- **Reference values.** `Fixtures/` holds what llbuild stored as signatures for a small build
  and for the same build at another place, the names clang and the Swift compiler gave index
  units, the hashes the Swift driver recorded for lists of arguments, and the names Xcode gave
  its DerivedData folders. `Scripts/test-fixtures.py` asks the tools again and writes the files
  anew. Run it after a change of toolchain: a difference in the files is a difference in what the
  build systems compute, and the tests then say where `ddporter` no longer agrees with them. It
  needs Xcode, makes two projects in `/Users/Shared/ddporter-fixtures` and removes them again,
  together with the two folders in DerivedData that asking Xcode creates.
- **Files the compiler writes.** Some tests compile a few lines of C or C++ in two folders of a
  scratch folder, relocate the first folder's output and compare it, byte for byte, with what
  the compiler, the linker and `dsymutil` made in the second: the name tables of debug
  information, a signed program, a dSYM. Others ask a tool to read what was relocated: clang a
  precompiled header, `llvm-cov` the coverage data of a program, the system a program that it
  is still running from the folder. They run where `xcrun` is.
- **Data made by hand** for everything else: byte patterns, packed strings, MessagePack, SQLite,
  the task store, and whole relocations of a small build folder in SwiftPM's and in Xcode's
  layout, through the library and through the built `ddporter`.

The module step needs a real build. One suite makes a small package, relocates its build and
builds again; what the step does for each kind of target, and the numbers of the folders of
precompiled headers, only the scripts below try.

`Sample/` is the small SwiftUI app used for the measurements, `SampleHeaders/` a project with
a prefix header. The scripts in `Scripts/` reproduce the measurements, and
[Docs/Results.md](Docs/Results.md) names the one behind each table; they contain the paths of
the machine they were written on.

`Scripts/audit/audit.sh` compares a relocated build folder, file by file, with two builds made
from nothing at the same place, and `Scripts/audit/builds.sh` then builds in both.
`Scripts/trial-coverage.sh` makes coverage reports from a relocated folder,
`Scripts/trial-xcode-app.sh` opens one in Xcode.app, and `Scripts/trial-sibling.sh` relocates
for a checkout with a package beside it. [Docs/Results.md](Docs/Results.md) has what they
found.

## Acknowledgements

The formulas `ddporter` evaluates were read from the open sources of Swift Build, llbuild,
SwiftPM, the Swift driver and compiler, and LLVM. Three files hold more than a formula:
`SwiftDriverOptions.swift` is a table generated from the Swift driver's list of options,
`LLVMHash.swift` follows LLVM's `ADT/Hashing.h`, and `XXH3.swift` implements Yann Collet's
XXH3. The Swift projects are under the Apache License 2.0 with Runtime Library Exception, LLVM
under the Apache License 2.0 with LLVM Exceptions, and xxHash, the reference implementation of
XXH3, under the BSD 2-Clause License.

## License

MIT, see [LICENSE](LICENSE).
