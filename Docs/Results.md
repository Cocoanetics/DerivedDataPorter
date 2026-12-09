# Results

Xcode 27.2 and Swift 6.4.2, Apple silicon with 12 cores, sources and build folders on APFS. A is
the original checkout, B the second. No build used the shared SDK settings from
[Modules](Modules.md).

Two things in these numbers do not come from relocation:

- **The first build in B plans the build once more**, see [How it works](How-It-Works.md). The
  "B first build" rows include that.
- **`swift build` and Xcode compile the package manifests again** for a location and environment
  they have not seen. Where a first build did that, it is noted.

## Sample: SwiftUI app with a local package

iOS Simulator, two architectures. `Scripts/xcode-build.sh`.

| Build | Time | What runs |
| --- | --- | --- |
| A from nothing | 10.0 s | 180 SDK modules, 32 compiles, 8 links |
| A unchanged | 1.3 s | nothing |
| `ddporter relocate` | 1.5 s | 527 of 2,552 files patched, 180 precompiled modules renamed, 2 modules emitted |
| B first build | 2.0 s | `ProcessInfoPlistFile`, `CopySwiftLibs` |
| B second build | 1.3 s | nothing |
| Edit, new function in the package: A / B | 3.0 s / 3.1 s | 16 compiles, 6 links each |
| Edit, comment only: A / B | 1.5 s / 2.1 s | 6 compiles each; B links |

## A production macOS app

505 Swift files (132k lines), 44 Objective-C files from packages, 8 remote packages, a
submodule, storyboards, an asset catalog, script phases, ad-hoc signing. B was an APFS clone of
A. `Scripts/trial-build.sh`.

| Build | Time | What runs |
| --- | --- | --- |
| A from nothing | 30.5 s | 431 Swift compiles, 44 C compiles, 299 modules, 11 links |
| A unchanged | 3.8 s | 3 `CodeSign`, 2 script phases |
| `ddporter relocate` | 5.2 s | 2,923 of 9,262 files patched, 1,218 signatures recomputed, 151 precompiled modules renamed |
| B first build | 5.7 s | no compile or link; 7 `ProcessInfoPlistFile`, `CopySwiftLibs`, and what A runs |
| B second build | 4.0 s | same as A |
| Edit, new top-level declaration: A / B | 7.9 s / 8.3 s | 47 Swift compiles, 2 links each |
| Edit, comment only: A / B | 7.1 s / 7.6 s | 3 Swift compiles each; B links |

The app in B passes `codesign --verify --deep` after its first build.

## Unit tests from a relocated build folder

Swift packages, each cloned to `<id>/a/<Name>` and `<id>/b/<Name>`. A builds its tests and
runs them, the build folder is relocated, B builds and runs the same tests from the relocated
folder. "B first build" is the number to compare with "A from nothing".

### xcodebuild

`xcodebuild build-for-testing`, then every test bundle with `xctest`. `Scripts/trial-tests.sh`.

| Package | A from nothing | A unchanged | relocate | B first build | What B compiles | Tests in B |
| --- | --- | --- | --- | --- | --- | --- |
| SwiftText | 40.1 s | 6.1 s | 9.8 s | 7.8 s | what A's unchanged build compiles, plus 3 links | 1,070 of 1,070 pass |
| SwiftMail | 65.8 s | 7.5 s | 12.5 s | 8.2 s | nothing | 1,324 of 1,324 pass |
| DTCoreText | 15.0 s | 1.6 s | 2.3 s | 3.0 s | nothing | time out in A and in B |
| SwiftMCP | 80.5 s | 16.9 s | 24.5 s | 17.4 s | nothing | 755 of 755 pass |

SwiftText has a build tool plugin that writes a version file on every build, so even A's
unchanged build compiles 6 files. B links what contains them once, see "comment only" below.
SwiftMCP has one whose commands generate a source file for two targets; they do not run again
in B. DTCoreText's test "Concurrent parses keep distinct table identities" never returns when
run with `xctest`, in the original checkout as well; the trial stops the bundle after two
minutes on both sides.

Xcode compiles the package manifests again in a shell environment it has not built in, as
`swift build` does. SwiftMail's first build in B then takes 14.0 s instead of 8.2 s.

### swift build

`swift build --build-tests` into a scratch folder, `swift test --skip-build` in B.
`Scripts/trial-swiftpm.sh`.

| Package | A from nothing | A unchanged | relocate | B first build | What B compiles | Tests in B |
| --- | --- | --- | --- | --- | --- | --- |
| SwiftText | 41.0 s | 3.9 s | 8.7 s | 7.8 s | what A's unchanged build compiles, plus 3 links | not run |
| SwiftMail | 73.6 s | 4.0 s | 6.3 s | 9.6 s | nothing | 1,121 of 1,121 pass |
| SwiftMCP | 92.1 s | 4.9 s | 9.4 s | 11.2 s | nothing | not run |

All three first builds in B compiled the package manifests again, which takes about 6 s for
SwiftMail. With the manifests in SwiftPM's cache SwiftMail's first build takes 5.2 s.

### Edits

| Edit | A | B |
| --- | --- | --- |
| SwiftMail, statement added to a function body | 7.5 s, 2 compiles, 6 links | 7.6 s, 2 compiles, 6 links |
| SwiftMail, one file in each of its six targets | 20.0 s, 12 compiles, 6 links | 19.5 s, 12 compiles, 6 links |
| SwiftMail, comment appended to a test file | 9.6 s, 2 compiles | 10.2 s, 2 compiles, 1 link |
| SwiftMail, comment appended to a source file | 5.7 s, 2 compiles | 7.5 s, 2 compiles, 6 links |
| SwiftText, comment appended to a source file | 4.0 s, 6 compiles | 6.6 s, 6 compiles, 8 links |
| SwiftMail, header of a C dependency touched | 7.8 s, 36 compiles, 3 modules | 18.8 s, 42 compiles, 54 modules |

An edit that changes code costs the same on both sides. The last three rows are what remains,
see [Modules](Modules.md): a file that is compiled without a change in its code gets its object
file written once in B, so what contains it is linked once, and the first change to a C header
compiles the Clang modules of the files that include it.

A second relocation, from B to a third checkout, behaves like the first, once B was built; see
[How it works](How-It-Works.md).

## MissionControl: package and app in one scratch folder

1,015 Swift files, ten direct package dependencies (swift-syntax, SwiftPorts, SwiftMCP, …), built
the way its `Scripts/build-all.sh` does: `swift build --build-tests --scratch-path <scratch>`,
then `xcodegen generate` and `xcodebuild build -derivedDataPath <scratch>/DerivedData`. One
`ddporter relocate` handles the scratch folder with the DerivedData folder inside it. The
checkouts are `MissionControl-agent-01` and `MissionControl-agent-02` in one folder, the way
MissionControl keeps its worktrees, so the folder name is replaced in all its spellings, see
[How it works](How-It-Works.md). `Scripts/trial-combined.sh` with `TRIAL_FOLDERS=slots`.

| Build | `swift build --build-tests` | `xcodebuild` | What runs |
| --- | --- | --- | --- |
| A from nothing | 223 s | 198 s | everything |
| A unchanged | 8.9 s | 24.2 s | nothing |
| `ddporter relocate` | 63 s, once for both | | |
| B first build | 23.8 s | 33.7 s | no compile or link; see below |
| B second build | 8.9 s | 24.2 s | nothing |
| Edit, statement added to a function body: A / B | 17.2 s / 16.0 s | 28.9 s / 27.2 s | 2 compiles and 10 links; 3 compiles and 4 links |

The relocation scans 136,000 files and patches 42,000 of them with 3.8 million replacements,
recomputes 28,343 signatures, redoes 51 code signatures, renames 315 precompiled modules and
emits 67 of 285 Swift modules again. A third of the time is the file scan, almost half the
module step.

### The first build

`swift build --build-tests` with nothing changed, in A and in B right after the relocation:

| Environment of the build | A | B |
| --- | --- | --- |
| One SwiftPM has built in at that place | 8.9 s | 14.3 s |
| One it has not | 18.7 s | 25.8 s |

The columns differ by the new plan, 4.4 s, and the tasks that follow it: 31 `CopySwiftLibs`, 40
`ProcessInfoPlistFile` and one signing. The rows differ by what SwiftPM compiles for an
environment it does not know, 40 package manifests and three plugins, see
[How it works](How-It-Works.md). The working directory is part of the environment, so a
checkout at a path SwiftPM has not built in is always a new one, unless builds run with a fixed
environment. The 23.8 s in the table above are such a build: the manifests are compiled, the
plugins are found compiled. With a function body edited before B's first build it takes 20.9 s,
the same edit in A 17.6 s, both in the first row.

A build of B right after the relocation, from any shell, takes the plan out of the first build
that counts. After it B behaves as A in both rows: 8.8 s and 17.7 s.

### A checkout that is newer than the seed

The usual case for a worktree: its sources are ahead of the build folder it receives. Here B has
one function body edited and one file added in a module that most others import, then gets A's
build folder, is built once, and is built again as its first user would. For comparison A is
brought to the same state and built. Both builds run each time, as in the table above.

| Build | `swift build --build-tests` | `xcodebuild` | What runs |
| --- | --- | --- | --- |
| `ddporter relocate`, B ahead of A | 63 s, once for both | | 2 of the 67 modules are emitted from A's sources |
| B, the build after relocating | 103.3 s | 50.9 s | 153 Swift files and 14 links; 178 Swift files and 9 links |
| A, the same change | 76.1 s | 51.3 s | 154 Swift files and 10 links; 98 Swift files and 4 links |
| B, next build | 9.4 s | 24.3 s | nothing, no new plan |
| A, next build | 9.0 s | 24.4 s | nothing, no new plan |
| Next build from an environment SwiftPM has not seen: B / A | 21.8 s / 17.5 s | | 40 manifests and 6 plugins on both sides, no new plan |

B's `swift build` compiles what A's does, links four products more and copies a few modules
more: an object file that is compiled again without a change is written once in B, as under
Edits above. B's Xcode build compiles the 80 Swift files of GitKit, which A's does not, and
links five products more; [What the trials found](#what-the-trials-found) has the reason. From
nothing the two builds take 223 s and 198 s.

A second run, started from another shell environment, so that both of B's builds after
relocating compile the package manifests as well: 111.7 s and 71.0 s, with Xcode compiling the
98 files that A's build compiles and no package. B's next build takes 9.0 s and 24.8 s, the one
from an environment not seen 18.7 s; A's 8.9 s, 24.6 s and 17.4 s. `Scripts/trial-seed.sh`.

### Other layouts

Numbered slots in one folder, `<Name>-agent-01` and `<Name>-agent-02`:

| Trial | A from nothing | A unchanged | relocate | B first build | B second build | What B's first build compiles | Tests in B |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SwiftMail, `swift build`, scratch folder `.build` inside the checkout | 75.0 s | 4.1 s | 6.2 s | 9.7 s | 4.2 s | nothing | 1,121 of 1,121 pass |
| SwiftMCP, `swift build` | 74.4 s | 5.0 s | 9.8 s | 11.5 s | 5.1 s | nothing | 755 of 755 pass |
| SwiftText, xcodebuild | 40.2 s | 6.3 s | 10.6 s | 8.1 s | 6.1 s | what A's unchanged build compiles, plus 3 links | not run |
| SwiftMCP, xcodebuild for the iPhone simulator | 96.0 s | 17.2 s | 17.6 s | 19.3 s | 17.9 s | nothing | 735 of 736 pass, as in A |

The first builds with `swift build` include the package manifests. SwiftMCP's build tool plugin
writes to a folder named after the checkout, `swiftmcp-agent-01`, which is renamed. Two of
SwiftMCP's tests depend on timing: one failed in one of four runs in B, the other in one run in
A. On the simulator the same test fails on both sides.

### Launching from a relocated folder

- `swifttext --version` runs from a relocated `swift build` scratch folder; `codesign --verify`
  accepts the binary.
- The Sample iOS app from a relocated DerivedData folder installs and launches in the iPhone
  simulator and responds to taps.

### What the trials found

- A patched executable or test bundle did not load: its code signature was stale. Fixed, see
  [How it works](How-It-Works.md).
- With differently named checkout folders (`stx-a`, `stx-b`) SwiftText recompiled all 582 Swift
  files of its own targets. The folder name of a root package is its Swift package name.
- 403 C++ and assembler files of swift-nio-ssl recompiled until their signatures were computed
  over the reduced argument list, see [Signatures](Signatures.md).
- `swift build` names the folder *above* the checkout in its tasks.
- The first edit of a target compiled every target that imports it, until the module step
  existed: 53 s instead of 14 s in MissionControl. See [Modules](Modules.md).
- `git reset --hard` in a relocated checkout wrote every file again, because git's index still
  held the old modification times. Fixed by refreshing the index.
- `swift build` compiled the plugins of a package again in the new location, and so did Xcode.
  Both keep a hash of the compiler's command line; SwiftPM's also covers the environment of the
  process. Fixed, see [Signatures](Signatures.md).
- The build commands of SwiftMCP's build tool plugin ran again in the new location, and what
  they generate was compiled again: 6 compiles and 3 links. Such a task has a hash of its paths
  in its name. Fixed, see [Signatures](Signatures.md).
- In numbered slots those commands still ran. The plugin's output folder had been renamed to
  `SwiftMCP-agent-02.output`, in the checkout's capitals. A volume that ignores case finds it
  under `swiftmcp-agent-02.output` as well, but the sandbox of the command names the folder as
  the volume spells it. Fixed: the folder is renamed in the spelling it has.
- `xcodebuild test` could not load test bundles from the external volume at all, in A as well.
  This is unrelated to relocation; the trial runs the bundles with `xctest` instead.
- In three of five relocations of MissionControl the first Xcode build in B compiled GitKit, in
  two of them swift-archive as well: 80 and 19 Swift files, 36.4 s instead of 33.7 s. Xcode had
  described the two packages with one compiler flag less than A's build folder remembers. A new
  build folder for A itself came out like B. Nothing to patch, see
  [How it works](How-It-Works.md).
- Three gates of libgit2 ran again in B. Its two `util.c` have object files with a hash in their
  name, and with B's hashes they change places among the gates' inputs. Nothing follows from it,
  see [Signatures](Signatures.md).
- Every kind of build keeps a plan of its own. In SwiftMCP `swift build --build-tests`,
  `swift test --filter` and `swift build` each planned once, 6.5 to 7.0 s for that build and 4.9
  to 5.2 s for the next of its kind; going back to an earlier kind found its plan again.
- One relocation reported two node signatures as not reproducible. They belonged to a source
  file that an earlier build had compiled and that was removed since. The build database keeps
  such entries, and the last plan that knew them was gone. Fixed: only nodes that a plan in the
  folder produces or reads are counted.
- MissionControl's Xcode build plans anew every time, in A as in B: `xcodegen generate` runs
  before it and writes other identifiers for three package products on every run. An unchanged
  build takes 24.5 s that way and 20.9 s without regenerating the project.

## Audit: a relocated folder against builds from nothing

The trials above ask whether a relocated folder builds like the original. This one asks what is
in it. SwiftMCP is built in one numbered slot, its build folder is relocated to the paths of a
second slot, and the second slot is built from nothing twice, at the path the relocated folder
was made for. Then every file of the three folders is compared. Two builds from nothing differ
from each other, so a difference counts only where the two native builds agree, or where the
relocated file has content of a kind that neither of them has. All builds and the relocation ran
with an environment of three variables. `Scripts/audit/audit.sh`, once with
`swift build --build-tests` and once with `xcodebuild build-for-testing`, whose scheme has code
coverage on.

| Files | `swift build` | `xcodebuild` |
| --- | --- | --- |
| In the relocated folder | 28,899 | 29,741 |
| In each native folder | 30,055 | 30,901 |
| Differing between the two native folders | 750 | 837 |
| The same bytes in all three | 23,545 | 23,894 |
| Differing no more than the two native builds do | 459 | 438 |
| Differing in order or in binary data only | 6 | 156 |
| Equal but for the names of precompiled modules | 3,363 | 2,225 |
| Differing otherwise | 504 | 1,784 |
| Under a name that differs in a hash | 815 | 626 |
| Only in the relocated folder | 171 | 606 |
| Only in the native folders | 1,422 | 1,424 |
| In one native folder only | 120 | 950 |

What stands behind the rows:

- **Names of precompiled modules.** The module step gives a precompiled module its new name
  when a target that can be compiled again needs it, see [Modules](Modules.md). What only
  targets of dependencies import keeps the name of the old place, and so does everything that
  names it: the object files, modules and index units of those targets. A name's hash has 24 or
  25 characters. Where the old and the new one differ in length, a length beside the name
  differs too, and the comparison counts such a file under "differing otherwise".
- **Under a name that differs in a hash** are the 62 modules that Clang precompiles for C
  targets, with three files beside each, which keep the hash of the old place (248); the index
  units of modules (182); under `swift build` the files of the original's plan (328), under
  Xcode its descriptions of packages and targets (108); and outputs that the Swift driver
  numbers itself.
- **Only in the native folders** are the cached Clang modules, which the relocation removes and
  the compilers build again on demand.
- **Only in the relocated folder** are the old names of renamed modules and index units, kept as
  links, and under Xcode the plan of the original. The two native Xcode builds of this run came
  out with different plans, see [How it works](How-It-Works.md): 442 of the 606 and 884 of the
  950 are the files of plans. A run in which the native builds agreed had 159 and 172.
- **Differing otherwise**, as far as it was looked into: cached Clang modules that the module
  step's scan had built again (170 and 150), see below; `.swiftsourceinfo` files and the Swift
  driver's records, which keep the time of every source file, and the sources of dependencies
  are cloned anew for every build from nothing; files in which a module name has another
  length; single files with an identifier or the name of a temporary folder; and with code
  coverage every object file that has coverage data and the products linked from them.

### What it confirmed

- **No old path.** A search of its own, not the one the relocation ends with, finds the old
  checkout, the old build folder or the old folder name, in the spellings a build derives from
  it, in no file of the relocated folder, and a packed path in none. In the original the same
  search finds them in 10,573 files and packed in 2,165.
- **Code.** 373 object files of the `swift build` folder are the native ones byte for byte.
  The other 1,575 differ from them in no code section, in no relocation and in no symbol name.
  What differs is `__debug_str` in all of them, the names of modules; the compiler's own hash
  `__swift_modhash` in 1,564; and where a name has another length, offsets: `__debug_info` in
  248, load commands in 265, the addresses of symbols in 27. The nine linked products differ in
  their UUID and in `__LINKEDIT`.
- **Debug information.** 7,552 name tables of the kind before DWARF 5 and 79 of DWARF 5 hold
  406,785 names, every one under its hash. The 7,368 tables that have a native twin at the same
  path are equal to it.
- **The build database.** 23,412 of the 23,413 rules have a native rule of the same name once
  the hashes of module names are erased; the one left names a file in a temporary folder.
  Signatures differ from the native ones for the seven `ProcessInfoPlistFile` tasks, and for
  three tasks that compile a module for a C target and are named after the old place. No rule
  depends on other rules than its native twin does. 194 sizes on record differ, of files in
  which a module name has another length; under Xcode 983, where coverage data has another
  length as well. Of 8,505 files on record 65 have another size and 72 another time than the
  record says, the same numbers as in the native folder: directories that changed after they
  were recorded, products that were signed after they were linked, links that are recorded as
  what they lead to.
- **The Swift driver's records** of all 73 targets equal the native ones in every part but the
  times of inputs, in which the two native builds differ as well. Every input in the checkout
  has the time on record.
- **The index store** opens, and every unit and record in it can be read, see
  [Index](Index.md).
- **The plan.** The plan that the first `swift build` makes in the relocated folder has the ID
  of the native folder's plan.

### What it found

| Finding | Now |
| --- | --- |
| Debug information named the sources of dependencies relative to a folder above them, `scratch/a/checkouts/…`, where no absolute path is to be found | replaced |
| A precompiled module kept the working directory packed six bits at a time | replaced; the check for leftovers looks for packed paths too |
| 32 C++ names in debug information lay under the hash of the old path | tables laid out again |
| Units depended on index units of modules under names that no longer existed | old names kept as links |
| The module step's scan filled a module cache folder that no build reads | scans with the search paths of a launched build |
| The cached standard library was dropped: sourcekit-lsp's first start took 14.1 s | kept: 1.0 s |
| Coverage data kept the old paths, compressed | lists of source files written again where they lie; names of functions stay, see [Code coverage](#code-coverage) |

[How it works](How-It-Works.md), [Modules](Modules.md) and [Index](Index.md) describe each.

With code coverage an object file differs from its native twin in its coverage data as well,
and 1,044 of SwiftMCP's 1,667 in the name of a symbol: a coverage record is named by a hash,
and for a function that is private to its file the hash covers the path. The linked products
then differ in a few addresses of their code. The table above was made before the lists of
source files were written again; [Code coverage](#code-coverage) compares what is left.

### What it costs

`Scripts/audit/builds.sh` builds in a copy of the relocated folder and in a copy of a native
one, each at the path it was made for: three times as it is, after a comment was appended to a
source file of the library target, and after a second comment.

| | `swift build`, relocated | native | `xcodebuild`, relocated | native |
| --- | --- | --- | --- | --- |
| As it is | 7.8 s | 5.6 s | 18.7 s | 17.9 s |
| Again | 5.0 s | 4.9 s | 15.5 s | 15.4 s |
| Again | 4.9 s | 4.8 s | 15.4 s | 15.4 s |
| First comment | 10.0 s | 8.0 s | 21.8 s | 18.8 s |
| Second comment | 6.6 s | 6.7 s | 17.5 s | 17.3 s |

The first build of the relocated folder plans anew and runs the seven `ProcessInfoPlistFile`
tasks and `CopySwiftLibs`. The first build of the native folder after the one from nothing
runs one `ProcessInfoPlistFile` as well. The first comment makes the relocated folder link:
seven products and three static libraries, because the compiler writes the object file where
the native folder's compiler leaves it alone, see [Modules](Modules.md). Both compile the same
two jobs. From then on the two cost the same. A comment is the edit that shows this: an edit
that changes code makes the native folder link as well, see [Edits](#edits). A build right
after relocating takes the planning away from whoever builds next, see
[How it works](How-It-Works.md).

The `xcodebuild` columns carry Xcode's two plans, see [How it works](How-It-Works.md). A
build in which the plugin's results arrive in the other order uses the other plan, makes it
where it does not exist yet, and runs the seven `ProcessInfoPlistFile` tasks. In the relocated
folder that was the first build, as after every relocation, and both comments; in the native
folder the first build, the third and the first comment. Beyond that the relocated folder
linked its seven products at the first comment, as under `swift build`. It also ran
`CopySwiftLibs` with every change of plan and the native folder never did: the native folder's
two plans happened to list the task's three environment variables in the same order, see
[Signatures](Signatures.md).

The cached Clang modules that the scan built again have the size of the native ones. Where
the two native builds agree with each other, five of them, three under Xcode, hold two entries
of a table of headers in the other order, presumably the order in which the compiler that
built the module met the files. Every other one differs in signatures alone, 153 and 112: a
module keeps the signature of each module it imports. Nothing reads one of them without the
others.

## Code coverage

SwiftMCP in numbered slots. Its tests run with `swift test --enable-code-coverage` in A, the
scratch folder is relocated, and `llvm-cov export` makes the reports.
`Scripts/trial-coverage.sh`.

| Report | Lines | Covered | Functions | Covered | Source files, named in |
| --- | --- | --- | --- | --- | --- |
| A: its test binary, the profile of its run | 345,202 | 60,399 | 45,488 | 6,979 | checkout A 370, build folder A 1,245 |
| B: the relocated binary, the same profile | 345,202 | 60,399 | 45,488 | 6,979 | checkout B 370, build folder B 1,245 |
| B: after a test run of its own | 345,202 | 60,321 | 45,488 | 6,914 | checkout B 370, build folder B 1,245 |

The second row is the test: a binary that was moved and a profile that knows nothing of the
move give the original's report, under the new paths, and `llvm-cov` has nothing to remark. The
third row differs as two runs in one place do, because some of these tests depend on timing;
another run in A covered 60,277 lines.

| Step | Time | |
| --- | --- | --- |
| A, build and test run | 97.1 s | 755 of 755 tests pass |
| `ddporter relocate` | 15.1 s | 14,073 lists of source files rewritten in 1,680 files, none left; 3 profiles left as they are |
| B, build and test run | 22.4 s | 755 of 755 pass; compiles and links nothing |

In the report `swift test` writes itself, 17,051 of 57,370 function names begin with an old
path, 14,879 with the old build folder and 2,172 with the old checkout: the names of functions
that are private to a file, which stay, see [How it works](How-It-Works.md).

Before the lists were rewritten, every file of a report from B stood under its old path. And a
profile in which the paths had been replaced, as in any other file, lost counts: 42,863 covered
lines instead of 60,277.

### Against a build from nothing

`TRIAL_NATIVE=1` builds B from nothing at the path the relocated folder was made for, with
coverage, and `Scripts/audit/coverage.py` compares the two. Of 1,677 object files and products
with coverage data 193 are the native ones byte for byte. In the others the coverage data
differs in what a relocation leaves and in nothing else:

| | Where relocated and native differ |
| --- | --- |
| Lists of source files | 8,302 have the native bytes, 389 the same names with room left at the end, 2,047 the same files with names relative to a directory |
| Names of functions | in 1,054 files equal once the old path is the new one, 127,100 names; in 430 files equal |
| Function records | 126,084 with the hash of such a name, 141,999 with the hash of a list that has other bytes; none with other content |
| Counters | 122,370 with the hash of such a name |

Outside the coverage data the files differ as in the audit above: names of modules in
`__debug_str`, the compiler's own hash, and in the nine linked products 1 to 16 bytes of code
at up to five places each, addresses of data that lies elsewhere because the native build's
compressed names have another size.

### Xcode and small programs

- **`xcodebuild build-for-testing -enableCodeCoverage YES`**, the test bundle run with `xctest`
  as in the trials above: 10,827 lists rewritten in 1,676 files. The relocated binary with A's
  profile gives A's report, 345,174 lines of which 59,957 are covered, with all 1,614 files
  under the new paths.
- **Four programs of one or two files**, C and Swift, each compiled as the compilers do by
  default and with `-enable-name-compression=false`: the report from the old profile, from a
  new run of the relocated program, from the object files and from a static library is the
  original's, with the files under the new paths. The Swift program with plain names keeps
  them, old path included, and its two files are listed as leftovers with a note.

## Precompiled headers

`SampleHeaders/` is a project with a prefix header: an Objective-C target of three
Objective-C files and one Objective-C++ file, and a Swift tool that uses it through a bridging
header. Xcode precompiles the prefix header once per language, into two folders named by a
number, see [How it works](How-It-Works.md). `Scripts/audit/audit.sh` and
`Scripts/audit/builds.sh` with `TRIAL_ACTION=build`.

Before the folders were renamed, the first build in B ran 62 tasks where a folder built from
nothing ran 5: it precompiled the header for both languages, precompiled 31 modules, compiled
the four files that include the header and linked. Since then:

| Build | Relocated | Built from nothing |
| --- | --- | --- |
| As it is | 5 tasks, 1.4 s | 5 tasks, 1.2 s |
| `Circle.m` edited | 18 tasks, 1.4 s | 18 tasks, 1.3 s |
| `Tally.mm` edited | 17 tasks, 1.6 s | 17 tasks, 1.6 s |
| `Legacy-Prefix.pch` edited | 57 tasks, 3.3 s | 26 tasks, 2.1 s |
| `Legacy-Prefix.pch` edited again | 26 tasks, 2.1 s | 26 tasks, 2.1 s |
| `Report.swift` edited | 22 tasks, 1.7 s | 19 tasks, 1.6 s |
| `Report.swift` edited again | 19 tasks, 1.5 s | 19 tasks, 1.5 s |

- The relocated folder has the two numbers of the native builds. One of them grew from 17 to
  20 digits, and in a second run with other paths both got shorter; the folder is then found
  under its old number by a link.
- All 2,749 rules of the build database have a native rule of the same name. Signatures differ
  from the native ones, where the two native builds agree, for 31 rules that precompile a
  module for the Objective-C files and are named after the old place, see
  [Modules](Modules.md). They are what the first edit of the prefix header runs in addition.
  The three tasks more at the first edit of the Swift file are the link of the tool and what
  goes with it: the edit is a comment, see [Edits](#edits).
- A relocation from B to a third checkout recomputed its 165 signatures and pointed the link
  at the folder's third name; the build there ran the 5 tasks. Relocated from a B that was
  never built, 24 `auxiliary-file` and 4 shell tasks were not reproducible, see
  [How it works](How-It-Works.md).

## Xcode.app

`xcodebuild -derivedDataPath` was the Xcode of all trials above. Xcode.app keeps a package in
two folders that it names itself and indexes what no build compiled, see [Index](Index.md).
SwiftMCP on 12 cores, both folders relocated, `Scripts/trial-xcode-app.sh`:

| | A | B, relocated |
| --- | --- | --- |
| Opened in Xcode, until its processes are quiet | 489 s | 29.5 s |
| Processor time for that | 693 core-seconds | 62 core-seconds |
| Index units afterwards | 3,437 | the same 3,437, none written |
| A source file opened | 5.6 core-seconds | 1.6 core-seconds, no compiler runs |

A's 489 s follow a command-line build of 90 s and are the index of everything that build did
not compile; B gets it with the folder. The two relocations took 24.9 s and 3.6 s. A second
run, for a fourth checkout, gave the same: quiet after 29.7 s and 59 core-seconds, no unit
written, 1.8 core-seconds for the source file. What Xcode shows from the index was not looked
at, see [Not tested](#not-tested).

## A package beside the checkout

A project can depend on a package in a folder beside its checkout, and that folder's name can
begin with the checkout's: `AppAShared` beside `AppA`. It does not move with the checkout, so
its paths have to stay, see [How it works](How-It-Works.md#a-folder-beside-a-moved-one).
`Scripts/trial-sibling.sh` builds a tool that depends on such a package, a Swift target on top
of a C target, with `swift build`, relocates the scratch folder for a copy of the checkout and
builds there.

| Checkout and copy | Package beside them | Files that mention the package afterwards | Files that name it after the copy | What B's first build compiles |
| --- | --- | --- | --- | --- |
| `AppA`, `AppB` | `AppAShared`, before this was handled | 0 of 37 | 35 | everything: 5 compiles, 3 links |
| `AppA`, `AppB` | `AppAShared` | 37 of 37 | 0 | the tool: 2 compiles, 1 link |
| `AppA`, `AppB` | `AppA2` | 37 of 37 | 0 | the tool: 2 compiles, 1 link |
| `AppA`, `AppB` | `AppBShared`, before this was handled | 37 of 37 | | everything: 5 compiles, 3 links |
| `AppA`, `AppB` | `AppBShared` | 37 of 37 | | the tool: 2 compiles, 1 link |
| `AppA`, `AppB` | `Shared`, to compare with | 39 of 39 | | the tool: 2 compiles, 1 link |
| `App-agent-01`, `App-agent-02` | `App-agent-01-shared`, before this was handled | 0 of 37 | 35 | everything: 5 compiles, 3 links |
| `App-agent-01`, `App-agent-02` | `App-agent-01-shared` | 37 of 37 | 0 | nothing |
| `App-agent-01`, `App-agent-02` | `Shared-lib-99`, to compare with | 37 of 37 | | nothing |

Before, the package's paths were replaced along with the checkout's and named a folder that
does not exist, `AppBShared`. The module step failed for both Swift modules over a header it
could not find there, and the build in B compiled what a build from nothing compiles. A
package named after the copy, `AppBShared`, kept its paths, but 12 rule signatures and both
records of the Swift driver could not be reproduced: on the way back from the new paths to the
old ones its name became `AppAShared`. Now the relocation makes the same number of replacements
as with a package of another name, and the build in B does the same. The tool compiles again in
the first rows because `AppA` and `AppB` are no names that can be told apart from code, see
[How it works](How-It-Works.md).

Under different parents the package is expected beside the copy as well. With `a/App`,
`a/AppShared`, `b/App` and `b/AppShared` the 37 files name `b/AppShared` afterwards and none
`a/AppShared`, and B's first build compiles nothing, before and now.

Why the end of a path is not looked for instead: in the scratch folder of SwiftMCP the paths of
the checkout and of the folder itself occur 521,384 times. 520,596 times a `/` follows and
123 times the end of a string. 665 times something else follows. 190 of those are MessagePack
values, each followed by the header of the next value. 475 are in index units, which store the
working directory, the folder above the checkout, and the path after it, `/SwiftMCP.build/…`,
with nothing in between, so that the two read like the checkout's path. A rule that asked for a
`/` or an end would have to know each such format.

A scratch folder with no such neighbour comes out as before. SwiftMCP's, 27,984 files in
2.0 GB, was relocated by the version before and by this one, without the module step: every
file is the same, byte for byte. With the module step the only files that differ are
precompiled modules which the compilers of that step write into the module cache, and those
differ between two runs of one version too.

## Not tested

- iOS device builds with real signing and provisioning.
- Products signed with a real identity that the build does not sign again: their page hashes are
  redone, but the signature over them cannot be.
- `swift build --build-system native`, which is deprecated.
- SQLite databases with `WITHOUT ROWID` tables or a write-ahead log (the code handles both, but
  neither occurred).
- Other Xcode versions. A changed formula shows up as "not reproducible" and a task that runs
  again, not as a wrong build.
- Build products outside the build folder, as with a custom `SYMROOT`. `--from-other` replaces
  a further path and was used for the two folders of Xcode.app, each relocated in its turn.
- Xcode's own coverage report. `xcodebuild test` could not load test bundles from the external
  volume, so no result bundle was made; the reports above are `llvm-cov`'s.
- What Xcode.app shows from a relocated index: jumping to a definition, finding callers,
  completing code. The trial had no look at the screen, see [Index](Index.md).
- A prefix header of a C++ target, and a precompiled header that a project makes with a build
  rule of its own.
- A package beside the checkout in a folder that Xcode or xcodebuild built. The trial used
  `swift build`; the packed strings of precompiled modules, which it does not write there, were
  tried on files made by hand.
