# How it works

A DerivedData folder is tied to two absolute paths: the checkout it was built from and its own
location. `ddporter relocate` makes a copy that is tied to two other paths instead.

## The constraint: equal length

Paths occur inside binary files (object files, serialized modules, MessagePack, bitstream
containers) where strings are stored with a length prefix or at fixed offsets. Replacing a path
by one of a different length would require understanding every such format. Replacing it by one
of the same length in bytes requires none. `ddporter` therefore refuses any pair of paths that
differ in length, before it touches anything. It compares resolved real paths, because those
are what the build records contain.

## What the build system compares

Xcode's build system (Swift Build on top of llbuild) decides per task whether to run it:

1. **Rule signature.** A 64-bit hash stored with each rule in `XCBuildData/build.db`. It covers
   the rule's name, inputs and outputs, all of which contain paths. See [Signatures](Signatures.md).
2. **File state of inputs and outputs.** The manifest says `file-system: device-agnostic`, so a
   file is identified by mode, size and modification time in nanoseconds. Inodes and device
   numbers are not used, which is what makes a clone acceptable at all.
3. **Tool-specific state.** The Swift driver keeps its own record with a hash of its arguments,
   and module files are named by a hash of their compiler invocation. See [Modules](Modules.md).

A relocation has to make all three agree with what a build in the new location would compute.

## The steps

| Step | What | Why |
| --- | --- | --- |
| Clone | `clonefile(2)` of the folder | Copy-on-write, keeps file timestamps |
| Remove logs | `Logs/` is deleted | Compressed, cannot be patched, not a build input |
| Precompiled headers | The folder of a precompiled prefix header gets the number of the new place | Otherwise the header is precompiled again and every file that includes it compiled, see [Precompiled headers](#precompiled-headers) |
| Derived caches | IndexStoreDB dropped; from the implicit module caches every precompiled Clang module, and each Swift module that names a moved path | Rebuilt on demand; a precompiled module is refused at another place, see [Modules](Modules.md) |
| Patch files | Same-length replacement in place, mtime restored | Paths in every text and binary file, in five spellings |
| Debug name tables | Laid out again where a name holds a path | A debugger finds a name by its hash |
| Coverage data | Lists of source files written again where they lie | They are compressed, and a coverage report names its files by them, see [Coverage data](#coverage-data) |
| Code signatures | Page hashes of every patched Mach-O file redone | The kernel refuses a file whose pages do not match, see [Code signatures](#code-signatures) |
| Rename files | Hashes of source paths in file names replaced | Outputs of equally named source files, see [Signatures](Signatures.md) |
| Patch databases | Through SQLite, not as bytes | Values can span pages; indexes must stay valid |
| Source times | Aligned with the original checkout, git index refreshed | Inputs are compared by mtime |
| Rule signatures | Recomputed in `build.db` | Otherwise every task re-runs |
| Swift driver records | Arguments hash replaced in `*.priors` | Otherwise the first edit recompiles the module |
| Modules | Precompiled modules renamed, their new names written into the Swift modules | Otherwise the first edit of a target recompiles every target that imports it, see [Modules](Modules.md) |
| Plugins | Hash replaced in the records of compiled plugins and in the names of their build commands | Otherwise the plugins are compiled again, their build commands run again and what those generate is compiled again, see [Signatures](Signatures.md) |
| Index units | Renamed; the unit of a precompiled module keeps its old name as well | Their names hash an absolute output path, see [Index](Index.md) |
| Directory times | Restored from the original | `clonefile` stamps directories with the current time |
| Check | Every file that was written is searched for the old paths, in each spelling | Reported as leftovers |

A build folder can name a further folder that has another path at the new place, as the two
folders do that Xcode.app keeps for a package, see [Index](Index.md). `--from-other` and
`--to-other` give such a pair of paths. They are replaced like the others; the folder itself is
not touched.

### Paths in five spellings

A path does not always stand in a file as its bytes.

- **Escaped.** `JSONEncoder` writes `/` as `\/`. Every path is searched and replaced in both
  spellings.
- **With a backslash before each space.** File lists, which name the sources of a target, and
  dependency files write a path that way, as a shell reads it. A path with a space, such as one
  in `~/Library/Application Support`, is replaced in that spelling as well, so the old and the
  new path need as many spaces. Left alone, a file list goes on naming the old checkout: the
  first build writes it again and compiles what it lists, and the module step finds the sources
  changed. Where the folder's name is distinctive, its own replacement covers this spelling.
- **Relative to a folder above it.** Clang and the Swift compiler shorten the paths in the file
  table of debug information: what a source file's path has in common with the working directory
  becomes the directory, the rest the file name. A dependency that is checked out into
  `/pool/scratch/a` and compiled from `/pool/slots/App` is recorded as `scratch/a/checkouts/…`
  in `/pool`, and the absolute path does not occur. The part from the first differing folder on
  is therefore replaced as well, but only where it begins a string or follows the unchanged
  folders before it, and only where the rest of the string names something that exists in the
  moved folder: a source folder can have the name of the moved one, as in `App/App/Main.swift`.
- **Packed.** A precompiled module is an LLVM bitstream. The compiler's own options in it, among
  them the working directory and the header search paths, are stored one character per operand
  and six bits at a time. A character takes twelve bits that begin at any bit of a byte, so
  such a path is no run of bytes in the file. How many bits it takes depends only on its
  length, which is why an equally long path replaces it in place.

A sixth spelling is compressed and is written again as a whole, see
[Coverage data](#coverage-data).

### A folder beside a moved one

A path is replaced with everything below it. Its bytes also begin the path of a folder beside
it whose name goes on: `/work/AppA` begins `/work/AppAShared`, which can be a package the
project depends on and which has not moved. What follows a path does not tell the two apart.
In text it is a `/` or the end of a string, but a binary file stores a path by its length, and
after it comes whatever is stored next, see [Results](Results.md#a-package-beside-the-checkout).

`ddporter` asks the file system instead. It lists what stands beside each moved folder under a
name that begins with the folder's own, and leaves an occurrence alone that goes on like one of
those names. The folder's name is treated the same where it is replaced on its own, in every
spelling: with `App-agent-01-shared` beside `App-agent-01`, `app-agent-01-shared` and
`PACKAGE:App-agent-01-shared` stay as they are. The same holds on the way back, where a stored
value is checked against the old paths before it is replaced: what stands beside the new folder
under a longer name is not taken for a neighbour of the old one. The check at the end counts a
path the same way, and so does `ddporter check`.

Three things are not such a neighbour:

- A string that announces its length and is exactly as long as the path is the folder itself,
  whatever follows it. MessagePack values and the packed strings of precompiled modules are
  written that way.
- A folder that moves as well, such as a build folder `App-agent-01-build` beside the checkout.
  Its own, longer path is replaced first, and its name changes with the checkout's.
- Under different parents, `pool/a/App` and `pool/b/App`, everything below `pool/a` is expected
  below `pool/b`, a package beside the checkout included: `pool/a/AppShared` becomes
  `pool/b/AppShared`.

The decision is made by the name alone. Where a neighbour's name is longer by a single
character, `wt-10` beside `wt-1`, a binary file can have that character after a complete path
by chance, and that occurrence then keeps the old path. Numbered slots of equal length are no
neighbours of each other.

### The checkout folder's name

When the root project is a Swift package (no `.xcodeproj`), Xcode uses the name of the checkout
folder as the package identity. It then appears on its own, outside any full path: in target
identifiers (`PACKAGE-PRODUCT:<folder>_<product>`, `PACKAGE:<folder>`) and in bundle identifiers
(`<folder>.<target>`). Those identifiers are part of rule names, so with only the full paths
replaced, every rule of the package's test targets counts as never built.

`ddporter` replaces the folder name in exactly these contexts: the identifiers above, the
`--bundle-identifier` argument of resource bundles, the output folders of build tool plugins
(`BuildToolPluginIntermediates/<folder>.output` and `plugins/outputs/<folder>`, in lowercase,
which are also renamed), and values in the binary task store that begin with `<folder>.`. A bare
name is not replaced anywhere else, because a folder called `App` would match far too much.
Packages that are referenced from an Xcode project are named by their own folder and are not
affected.

One use has no context to match: the folder name is also the Swift package name
(`-package-name`, lowercased and with `-` turned into `_`). The compiler writes it into every
module, where it decides what `package` declarations are visible. A folder called `main` or
`App` cannot be replaced there, because the same bytes occur in countless identifiers. With such
names the root package's own Swift targets compile again; dependencies do not.

Two layouts avoid that:

- **Numbered slots in one folder**: `pool/SwiftText-agent-01`, `pool/SwiftText-agent-02`. A name
  of at least ten bytes with a letter and a digit is distinctive enough to be replaced wherever
  it stands, in all three spellings (`SwiftText-agent-01`, `swifttext-agent-01`,
  `swifttext_agent_01`), including inside compiled modules. The seed needs such a name too.
- **The same folder name under different parents**: `pool/a/SwiftText`, `pool/b/SwiftText`.
  Then nothing has to be replaced.

In both the names must be equally long. `ddporter` also replaces the differing folders above the checkout (`pool/a` →
`pool/b`) where their name ends, at the end of a path or before the next `/`, because
`swift build` uses that folder as the working directory of its tasks.

### Code signatures

The linker signs every arm64 executable, library and test bundle ad hoc: a table with one hash
per page of the file. Replacing a path inside such a file leaves the table stale, and the kernel
refuses to load the file; a test bundle then fails with no message at all. The table has a fixed
size, so `ddporter` recomputes the hashes of every Mach-O file it patched, in place. A signature
made with a real identity additionally signs the table, which cannot be redone without the
identity; the build signs such products again.

The system remembers the signature of a program or library it has run or loaded, and it
remembers it for the file, not for the path. Bytes that change in that same file no longer hash
to what the system remembers, even with the table in the file redone, and the program is ended
the next time it is started (`Killed: 9`, in the crash report "Code Signature Invalid"): every
time while an earlier start of it still runs, now and then after that. A clone is a file of its
own that has never run, so a relocation writes into the files it has cloned. With `--in-place`
the folder was there before, and what is in it may have run. There a signed file that has to be
patched is replaced by a clone of itself first, and the clone is patched. It has the name, the
permissions and the times of the file it replaces, its folder keeps its time, and a program
that still runs keeps the file it was started from.

The system also ends a process that reads a changed page of such a file through a memory
mapping, which is how `ddporter` searches files. It maps them so that it is given the bytes as
they are (`MAP_RESILIENT_CODESIGN`), and `check` reads a folder whose programs somebody else
changed where they lie.

A signature can cover more than the pages. `swift build` signs a test bundle itself, with its
resources sealed, and the signature then holds a hash of the bundle's `Info.plist`. For a root
package that file names the checkout folder, as the bundle identifier
(`swiftmcp-agent-01.SwiftMCPTests`), and is patched like every file. That hash is not redone:
`codesign --verify` calls such a bundle's `Info.plist` invalid after a move, and still does
after the first build in the new place, which does not sign the bundle again. The bundle loads
all the same and its tests run, 755 of 755 in SwiftMCP. Checkouts with the same folder name
leave the file as it is.

### Precompiled headers

A target with a prefix header (`GCC_PREFIX_HEADER`) has it precompiled once for every set of
compiler options, into `PrecompiledHeaders/SharedPrecompiledHeaders/<number>/<header>.gch`. The
number is a hash of the compiler's command line, which names the checkout and the build folder,
see [Signatures](Signatures.md). At a new place Swift Build asks for the header under another
number, finds none, precompiles it and compiles every file that includes it.

`ddporter` computes the number from a task that compiles with the header, and only if that
gives the number the folder has, computes it for the new paths and renames the folder. The
number is replaced wherever it stands, like a path.

A number has up to twenty digits, so the new one can be longer or shorter than the old: 17 and
20 digits in the fixture `SampleHeaders`. Then it cannot be replaced in place. It is written
with its new length where the build system looks for the folder: in the manifest, the task
store, the build description and the build database, which `ddporter` reads and writes as what
they are. Files that only a compiler reads back, dependency files, scan results and index
units, keep the old number and find the folder by a link under its old name. Once the build folder
returns to a place, that link has the number the folder needs, and the folder takes its place.

### Names in debug information

Beside its debug information an object file has tables that lead from the hash of a name to
whatever bears it: `__apple_names`, `__apple_types`, `__apple_namespac` and `__apple_objc`
before DWARF 5, `__debug_names` since. C++ names a lambda after the place it stands at, so a
name can hold a path:

```
I2DFromCBB<(lambda at /pool/scratch/a/checkouts/swift-crypto/…/a_bool.cc:25:37)>
```

With the path replaced, the name lies under the hash of the old one, and a debugger that looks
the name up does not find it. `ddporter` computes the hashes of the names that changed and lays
the table out again. A table is as large wherever its entries lie, so that happens in place,
in the object files inside a static library and in the slices of a universal file as well. In
a dSYM `__apple_types` also keeps a hash of each qualified name, which is corrected by the
difference.

A table that cannot be laid out again stays as it is and is counted as not reproducible: one
in 64-bit DWARF or with more than 127 kinds of entries, changed names that shared a hash and no
longer do or that come to share one, and in `__debug_names`, whose hash ignores case, a changed
name that is not ASCII. Names that share a hash before and after move together: a type
`Cleanup<(lambda at …)>` and the function `cleanup<(lambda at …)>` that makes one differ in case
only, which that hash ignores. Not
noticed is a type of a dSYM that is declared inside something whose name holds a path: its own
name did not change, its qualified one did. Nothing but the lookup by name depends on these
tables.

### Coverage data

A file compiled with code coverage lists its source files in the section `__llvm_covmap`,
compressed with zlib, where no search finds a path. Each function record in `__llvm_covfun`
names its list by a hash of the list's bytes. Linking keeps the lists of all object files, so a
test binary has thousands. `ddporter` writes each list again with the new paths, in the room the
old one has, in the first of these ways that fits:

1. As the compiler writes it.
2. With the names relative to a directory. The first entry of a list is a directory that a
   reader joins relative names to; the compiler puts its working directory there and writes
   every name in full.
3. Not compressed, with the names in full and then relative to a directory. A list of one or
   two sources hardly compresses at all, and written out it can be the smaller one.

Room that is left is filled with zeros, which a reader skips, and every function record gets
the hash of its list as it is now. In SwiftMCP, whose two checkouts differ in one digit, 8,498
of the 10,934 lists in object files and products compressed to the size they had, 389 to less
and 2,047 to more; those 2,047 fit with relative names. A list that fits in no way stays as it
is, and so does the coverage data of a file that is not laid out as expected. The summary
counts both, and a coverage report lists the files concerned under their old paths until they
are compiled again.

**Names of functions stay.** A profile, the file a test run writes and `llvm-profdata` merges,
finds a function by its name. The Swift compiler puts the path of the source file in front of
the name of every function that other modules cannot see, `internal` and `private` ones and
closures. Clang names a `static` function after its file too, but without the folders. The
names lie in `__llvm_prf_names`, compressed as well, and a hash of each in the function's
counters and in its record. `ddporter` leaves all of that and every profile as it is, so that a
profile fits the relocated binary whether it was written before the move or after it: a report
made from the relocated test binary and the profile of the original run has the original's
counts, file by file, under the new paths. A profile is a table keyed by those names, so a path
replaced in one would break it. Profiles are recognized by their first bytes and skipped, and
the check at the end of a relocation does not count them; `ddporter check` lists them.

What that costs: where `llvm-cov` lists single functions, it shows such a function under its
whole name, old path in front, until its file is compiled again. It takes the path away only
where it is the path of the function's file. In SwiftMCP's report these are 17,051 of 57,370
function names. No file name, no count and no total is affected.

A file compiled with `-enable-name-compression=false` holds the names plain, where the search
for paths finds them. They are put back as they were, and the summary names such files among
the leftovers.

### Source modification times

A fresh `git worktree` gives every file a new mtime, which would make every source look
changed. Files in the new checkout that are byte-identical to the original get the original's
mtime; files that differ keep theirs and are rebuilt. Creating the new checkout as an APFS
clone of the original keeps file mtimes by itself, but not directory mtimes, so the step is
needed either way.

Git keeps the size and times of every tracked file in its index, and a file whose times differ
counts as possibly modified until git has compared it. `git status` does that comparison.
`git reset --hard` does not: it writes every such file again, which would give all sources a new
mtime and make the next build compile everything. So after aligning the times `ddporter` runs
`git update-index --refresh` in the new checkout and in each submodule. It changes no file of
the checkout.

### Verify before applying

Every derived value is treated the same way: evaluate the formula for the old paths, compare
with what is stored, and only if it matches evaluate it for the new paths and write the result.
A formula that does not reproduce the stored value changes nothing and is reported as
"not reproducible". The worst outcome of a wrong or outdated formula is that a task runs again.

This is also why a relocated folder is built once before it is relocated again. Its plan is the
original's with the paths replaced, and two kinds of value in it are left as they were, because
no build reads them: the signature the manifest keeps for a shell task, and the hash the task
store keeps of a task's action. A relocation from that folder cannot reproduce them from the
replaced paths, and leaves the tasks concerned to run again, 24 `auxiliary-file` and 4 shell
tasks in the fixture. The first build makes a plan of its own, and a relocation after it
behaves like the first.

## What the first build still does

The folder `<id>.xcbuilddata` holds the build plan, and its ID covers every path (see
[Signatures](Signatures.md)). The first build in the new location therefore plans anew, as a
build in the original does after a file was added or a setting changed. With the new plan three
kinds of task run:

- `ProcessInfoPlistFile`, once per target. Its action names a file by a path that contains the
  plan's ID. It writes its output only if that changed, so nothing follows from it.
- `CopySwiftLibs`, which finds the libraries in place and leaves them.
- Signing of a product whose plan lists an input the plan before did not have. A resource bundle
  becomes an input of signing only once it exists, so the first plan after a build from nothing
  differs in that from the one before.

No source file is compiled and nothing is linked, with one exception under Xcode that the next
section describes. Planning and these tasks take 1 s in SwiftMail and 5.5 s in MissionControl
with its 15,000 tasks, 4.4 s of that for the plan; [Results](Results.md) has the times of whole
builds.

Every kind of build has a plan of its own: `swift build`, `swift build --build-tests`,
`swift test` and each Xcode scheme. `swift test --skip-build` builds nothing and needs none. The
plan of a `swift build` does not depend on the environment of the process. To keep the planning
away from whoever builds first, run that build once after relocating; a later build of the same
kind from any shell then starts as it does in the original. The plan of an Xcode build covers
the environment as well, and the project: where a generator writes the project before every
build and its output differs from run to run, as XcodeGen's does for package products that a
target embeds, every Xcode build plans anew in any checkout. The build after relocating then
takes away the tasks above, not the planning.

Xcode can also have two plans for the same tasks. SwiftMCP has a build tool plugin that
generates a source file for two targets. Xcode gets the plugin's results for the two in an
order that differs from run to run, and the ID of the plan follows the order: of 25 builds at
two places, 13 had one order and 12 the other, and at each place an order always came with the
same ID. The manifests of
the two plans are the same. A build that comes out with the other ID than the build before it
runs the seven `ProcessInfoPlistFile` tasks again, in a folder that was built from nothing as
in a relocated one. An unchanged build took 15.4 s with the plan of the build before it, 15.5 s
with the other one, and 17 s when the other one did not exist yet. The six `swift build` runs
of the same trial kept their plan.

### Xcode's descriptions of packages

Xcode keeps its description of every package, with the compiler flags of each target, in
`XCBuildData/PIFCache`. The name of an entry depends on where the package lies and not on what
the description says, and Xcode hands over a description only when no entry has its name. A
build folder therefore lives with the descriptions its first build wrote. After a move no name
fits any more. Xcode describes every package anew, and the copy builds with the new descriptions
while the results it holds belong to the old ones.

The two are equal unless Xcode derives a description differently from one time to the next. It
did for the two dependencies of MissionControl that are pinned to a branch or a revision and
requested with `traits: [.defaults, …]`, GitKit and swift-archive: the name `default` is
sometimes passed to the compiler as a condition, `-Ddefault`, and sometimes not. SwiftPM
registers what each package asks of its dependencies while it loads the manifests in parallel,
and the order seems to decide whether the name stays in the set. Certain is that runs with equal
inputs differed: of five copies of one build folder, the first Xcode build of two compiled
neither package, of one GitKit, and of two both, 80 and 19 Swift files in 3 s. A new build
folder for the original checkout differs from its old one in the same way.

`ddporter` leaves the entries under their old names, where nothing finds them: the formula of
the name is not known. `swift build` hands over its whole description with every build; there
the flag appeared in neither checkout.

### SwiftPM's own caches

`swift build` keeps two caches that are keyed by the environment variables of the process, all
of them but a few terminal settings, so `PWD` and `OLDPWD` as well:

- compiled package manifests, in `~/Library/Caches/org.swift.swiftpm/manifests`;
- compiled plugins, in `<scratch>/plugins/cache`.

The working directory is one of those variables. The first build in a new checkout therefore
compiles every manifest again, and so does a build from another shell session or an agent
session with variables of its own, in the original checkout as well: 6 s for SwiftMail's 24
manifests, 10 s for MissionControl's 40. A fixed environment avoids that:

```
env -i HOME="$HOME" PATH="$PATH" TMPDIR="$TMPDIR" swift build …
```

A new checkout then compiles only the manifests of the packages inside it, for SwiftMail one
of the 24. `ddporter` corrects the plugin records for the new paths, so the same environment
finds the plugins compiled. The manifest cache is not part of the build folder and stays as it
is.
