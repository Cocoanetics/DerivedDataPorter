# Modules

## Explicit module names depend on paths

With explicit module builds every Clang module is compiled to `<Name>-<context hash>.pcm`. The
context hash is computed by the dependency scanner over the module's compiler invocation and
the hashes of its dependencies, printed in base 36 (24 or 25 characters, so not even the length
is fixed).

Found by letting the driver print its jobs for two checkouts and comparing them, these paths
enter the hash:

| Input | Affects |
| --- | --- |
| `-ivfsstatcache <DerivedData>/SDKStatCaches.noindex/…` | every module |
| the folder the modules are written to (`-fmodule-file=` paths of dependencies) | every module with dependencies |
| header search paths of the project's own targets | modules of the project's C and Objective-C targets |

`swift build` uses the same engine. Both locations follow from the scratch path
(`DERIVED_DATA_DIR` is `<scratch>/out`), wherever the scratch folder is.

## What one edit cost in a moved folder

In a moved folder the files still carry the names computed for the old paths. The build is up to
date, so nothing notices. Then a source file changes:

1. The Swift driver plans the file's target again. Its dependency scan now computes the names
   for the new paths, finds none of them and compiles every precompiled module the target needs.
2. A Swift module lists the module files it was built against. Built against other names, the
   target's own module comes out different although nothing in its interface changed.
3. Every target that imports that module sees a changed input and compiles again, emits a
   module that differs for the same reason, and so on down the dependency graph.

A change inside one function body of MissionControl's `DecisionKit` took 53 s with 27 compiles
and 13 links where the original checkout needed 14 s and 2 compiles. Each target paid this once,
on its first edit.

## The module step

`ddporter relocate` therefore leaves the folder as the old build would have left it at the new
place. It compiles no source file. It works on every Swift target that is built with explicit
modules, for Xcode builds and for `swift build`:

| Part | What |
| --- | --- |
| Plan | The Swift driver that built the target is run again with the arguments Swift Build recorded, plus `-driver-print-jobs`. It scans the dependencies at the new place and writes the target's explicit module map; no job runs. |
| Rename | Comparing that map with the one of the old build gives the old and the new name of every precompiled module. The file gets the new name, whatever has that name already. The old name stays as a relative link to it: other precompiled modules and the debug information of object files still use it, and Clang refuses a module it finds in two files. |
| Patch | If another target imports the target's module, the new names are written into that module, see below. |
| Emit | A module that cannot be patched is emitted by the compiler: the one job that only emits the module is run, with every output sent to a scratch directory. The compiler finds every imported module as the old build left it. |
| Place | The new module replaces the old one and every byte-identical copy of it (inode, permissions and times stay). The size llbuild remembers for those files is corrected in `build.db`, and the new module map replaces the old one. |

The module has to be the one of the old build, only with the new names in it, or the targets
that import it would no longer match it. A patched module is that whatever became of its sources
since. One that the compiler emits is made from the sources the old build
compiled: a file that differs in the new checkout is read from the old checkout, provided it is
still there as it was built. The files the job read are compared with llbuild's records
afterwards; if one of them changed since the build, the result is discarded.

### Writing the names into a module

A Swift module is an LLVM bitstream. The paths of the checkout and the build folder in it are
replaced like in any other file, as they keep their length. What is left are the names of the
precompiled modules, and a hash in base 36 can come out a character shorter or longer. A module
that the compiler emits at the new place differs from the old one in this and nothing else:

| Where | What |
| --- | --- |
| input block, entries of the explicit module map | the file name of each precompiled module |
| options block, options for Clang | `-fmodule-file=<name>=<path>` for each of them |
| the length of each block around these | counted in words of 32 bits; a name with a character more can take a word more |
| index block and SIL index block | the bit of the file at which each declaration, type, conformance, function and so on begins, in lists and in one hash table: all move with what stands before them |

`ModulePatch` writes these anew. On a MissionControl seed all 62 modules came out byte for byte as
the compiler emits them, in a tenth of a second together, where the module jobs and the driver runs
to plan them took 160 s of processor time.

The records are not a stable format. A module says which version of it it has, and only the
versions in `ModulePatch.knownVersions` are patched: 0.1003, that of Swift 6.4. For a new one,
compare the records of `index_block` in Swift's `ModuleFormat.h` and of `sil_index_block` in
`SILFormat.h` with the ones `ModulePatch` lists, then a patched module with one the compiler emits.
Until then, and whenever a module has an unknown record or names a precompiled module that its
target's map does not have, the compiler emits it as before.

A module job had a second use: the compiler refuses precompiled modules that do not match, and so
the step found folders in which no build could succeed any more. Each precompiled module records
the size of those it was built against, which is what the compiler compares. The step compares it
as well before it patches, and a target with modules that do not match gets its module job.

### Names that are there already

A build folder that is relocated again and again returns to places it was at before. Each place
has its own name for a module, so names of the last stay are there: links that later moves left,
and files that no planned target named when the folder moved on.

Such a file is not the one the targets were compiled with, but as a rule an older one. The
compiler compares the size of a module with the one that its importers recorded and refuses it:
"module file … is out of date and needs to be rebuilt". No build gets past that. The driver asks
for a module under this one name and goes by times, and the older file is older than all that
import it.

So the file that the map of the old build names gets the new name in any case, and keeps its size
and its time. Another free name would not help, as the driver would not look for it. Nor would a
comparison: of two files with one size the compiler takes either, and would silently be given the
older one. What the old names lead to is looked up before the first file moves, since the new
name of one module can be the old name of another.

In these cases the step removes the module, with a note, and the next build compiles it and what
imports it:

- The maps of two targets name files of different sizes for one new name.
- The file that the old map names is gone, and another one has the new name.
- The replaced file was the newer one and had another size. What was compiled with it looks up to
  date beside the older one.
- The compiler refuses a module in a module job. The folder was in this state before the move.

The links of earlier moves stay. Precompiled modules, the debug information of object files, index
units and the maps of targets that are never planned name a module as it was called when they were
written, however many moves ago. Only a search of the whole folder could tell which names nothing
uses any more. A module has at most one link for each other place the folder was at, and macOS
follows 32 in a row; the step itself follows any number.

### What it leaves out

What the step leaves out, because it cannot matter:

- **Targets of dependencies.** A target that is built only from files inside the build folder
  (the checkouts of package dependencies) and imports no module from outside it is never
  compiled again, so its module is never emitted again. The summary counts them as "not needed:
  … of dependencies". A source that a build tool plugin generated does not count as such a file:
  a prebuild command runs before every build, and SwiftButler's writes its version file each
  time. That target is compiled in every build and emits its module again, and with the old
  names in the module on disk every target that imports it would be compiled as well, ForgeCore
  and its tests in MissionControl.
- **Modules nothing imports** (test targets, executables). They are planned, because their
  precompiled modules need the new names, but not emitted: "… that no target imports".

What it leaves alone is listed with a reason and the names of the modules. Editing such a target
costs what it cost before the step existed; everything else is unaffected.

| Reason | Meaning |
| --- | --- |
| sources changed | The module cannot be patched, and a source file differs from what was built and the old checkout does not have it as built either. Typical when the seed was edited after its last build. |
| inputs changed | A header or module the job read is not as the old build saw it. |
| no separate module job | The target is compiled in one compiler run (whole-module optimization), which emits the module along the way. |
| driver failed, module job failed | The compiler's first error line follows as a note. |
| sources missing | A source file of the target is not where the driver would read it, typically in a seed whose checkout moved on since its last build. The driver could not plan the target, so it is not run; the target still gets its map derived from the other runs if they named all its paths. The file follows as a note. |
| no module map, precompiled module missing | The old build's records of the target are incomplete. |
| module not on record, module not writable, module missing | The module file cannot be replaced, or llbuild's record of it could not be corrected. |
| module shared | The target's old module was byte for byte another target's, as a program's can be the one of the variant its tests import, and each file is a copy of the other. The other target's new module went into both, and this one's differs from it. Where the two new modules are the same, the target counts as unchanged. |

The step runs the compiler recorded in the build folder, so the toolchain that built the folder
has to be installed. `--skip-modules` turns it off: no compiler runs, and the first edit of each
target costs as described above.

The driver runs in the directory the build ran it in. For a package that Xcode built that is
`<checkout>/.swiftpm/xcode`, which Xcode makes when it opens the package and a new checkout
lacks. The driver then fails without a message and every target is left alone. `ddporter` makes
a missing directory for the time of the step and removes it again, and a driver that says
nothing is reported with its exit status.

### Cost

Few driver runs, about 1.4 s each on an idle machine and limited by the number of cores: as many
as it takes to learn every new name. On copies of a MissionControl seed with 360 targets, 12 runs
instead of 72 planned the 108 targets that need new names, and the step took 5 s instead of 24 s
and 34 s of processor time instead of 193 s (12 cores, load average 14 to 18). The longest driver
run sets most of that. The scan of each of the other targets fills its folder of the
implicit module cache when a build plans the target for the first time, no longer in the step.

For modules that the compiler has to emit there is one driver run per target, and one module job
per imported module. A target's module job runs as soon as
the target is planned, on the thread that planned it, while the driver plans the others: the
module jobs take longer than the driver runs, and their longest sets the end of the step. The
targets whose module is emitted are planned first, the largest module first. In MissionControl
the longest module job, 14 s on a busy machine, expands macros with a plugin built for
debugging; it began after 11 s of driver runs and now begins after one. On copies of a
MissionControl seed on a machine with 12 cores the step took 21 to 22 s instead of 28 to 35 s
at a load average of 10 to 16. At 20 to 30, when every core is busy anyway, overlapping gains
less: 20 to 27 s instead of 22 to 30 s in alternating runs. Placing the modules looks for the
rules that record their files in one pass over each build database, no longer in two for each
file: 0.5 s instead of 1.3 to 1.9 s.

The other targets need only their new map. A module's new name follows from its old one, and
most targets share their modules with others, so the driver also plans as few of them as name
every module path the rest use, the one that names the most paths not yet named first. Each
remaining target's map is its old map with every path replaced by the one those runs found; a
target whose map names a path no run found, or one two runs placed differently, is planned by
the driver. A target with a missing source file is neither chosen to name paths nor run: its
run would fail, and the targets it was to name paths for would need a second round of runs.
On a copy of a MissionControl seed whose checkout had lost files of 42 test targets, that
second round and the choice of targets took planning from 0.7 s to 3.3 s. On a MissionControl seed with no module to emit, 11 driver runs gave the maps of
101 targets, each byte for byte the map the driver writes, and planning took 5.4 s instead of
14 to 15 s.

| Project | Swift targets | Planned | Patched | Emitted | Time |
| --- | --- | --- | --- | --- | --- |
| SwiftMail, before modules were patched | 30 | 6 | – | 1 | 2 s |
| MissionControl (`swift build` and Xcode in one folder), before | 285 | 104 | – | 67 | 28 s |
| MissionControl | 360 | 12 | 62 | 0 | 5 s |

### What remains

- **The first compile of a file writes its object file.** The compiler leaves an object file
  alone when the code it would write is the same as before. It decides that by a hash it keeps
  in the object file (`__LLVM,__swift_modhash`). The hash covers the debug information, which
  holds paths, and it cannot be computed without compiling, so after a move it never matches.
  For the edited file that makes no difference. A file that is merely compiled along with it
  gets its object file written once, and what contains it is linked once, where the original
  could skip both. In SwiftMCP the first edit linked seven products that way and took 10.0 s
  instead of 8.0 s; the second edit took 6.6 s, as in a folder built from nothing.
- **Modules that only dependencies use keep their old names.** The step gives a precompiled
  module its new name when a target that can be compiled again needs it. What only targets of
  dependencies import is never asked for again and stays as it is called. The audit in
  [Results](Results.md) counts the files that differ from a build from nothing in these names
  alone.
- **C and Objective-C targets.** Clang scans each source file on its own and names modules for
  that file's language options. Those names are not in any Swift target's module map. The first
  edit of a C file compiles the modules that file includes. In the fixture `SampleHeaders` the
  first edit of an Objective-C file cost what it costs in a folder built from nothing, 18 tasks,
  and the first edit of the prefix header 57 tasks instead of 26: the 31 modules that the files
  including it use were precompiled again, 3.3 s instead of 2.1 s. The second edit ran 26.

## Xcode: two shared locations

```
SDK_STAT_CACHE_DIR=<shared>
SDK_EXPLICIT_MODULES_OUTPUT_PATH=<shared>/SDKExplicitPrecompiledModules
```

Both default to locations inside DerivedData. Pointing the seed build and every checkout at one
shared location makes the SDK module names identical everywhere, and the SDK modules exist once
instead of once per checkout. With the module step this is no longer needed for a cheap first
edit; it saves disk space and the renaming. Modules outside the build folder are never renamed.

`swift build` takes no build settings, and none of these attempts moved its modules:

| Attempt | Result |
| --- | --- |
| `XCODE_XCCONFIG_FILE`, `-Xxcbuild` | Not applied. |
| `EnableSDKStatCaching=NO` alone | Modules without dependencies keep their names, all others do not. |
| `-Xswiftc -sdk-module-cache-path -Xswiftc <shared>` | No effect: the generated option comes later on the command line and wins. |
| The same through `-Xfrontend` | No effect: the scan runs in-process and ignores it. |
| The same through `ADDITIONAL_SWIFT_DRIVER_FLAGS`, which the driver appends last | No effect: Swift Build gives the driver an environment of its own. |

## Implicit module cache

`ModuleCache.noindex` holds what compilers built on demand: precompiled Clang modules, and Swift
modules compiled from interfaces.

- **A precompiled Clang module** names the cache and the working directory it was built for, in
  packed form (see [How it works](How-It-Works.md)). Kept at another place it makes sourcekitd
  fail with "Loading the standard library failed", even when a search for bytes finds no old
  path in it. All of them are removed; the compilers build them again on demand.
- **A Swift module** in a cache keeps its paths as plain bytes. One that names a moved path is
  removed, any other stays as it is. The standard library is such a module where the toolchain
  has no prebuilt one that fits, and it takes longer to build than everything else in a cache,
  see [Index](Index.md).

A cache keeps its modules in folders named after a hash of the compiler's options. A folder that
is left empty is removed.

The dependency scan of a build keeps modules of its own in such a folder, named after a hash of
all header search paths, those from the environment included. The scan runs inside the build
service and sees the service's environment, not the recorded one the compilers get. Xcode's
service has no search paths in it. `swift build` is its own service, and `/usr/bin/swift` starts
it through `xcrun`, which adds `CPATH=/usr/local/include` unless `SDKROOT` is set. The module
step therefore scans with the variables a build launched from the same environment would have.
Without that it filled a folder no build reads.

## Alternative: compilation caching

With compilation caching the scanner derives a module's context hash from its cache key
(`getModuleContextHash` in Clang's `ModuleDepCollector.cpp`: "Cache keys have better
canonicalization, so use them as the context hash"), and with prefix maps the key holds no path
of the checkout or the build folder. Module names are then the same in every checkout, and no
module step is needed.

Xcode:

```
COMPILATION_CACHE_ENABLE_CACHING=YES  COMPILATION_CACHE_CAS_PATH=<shared>
SWIFT_ENABLE_PREFIX_MAPPING=YES  CLANG_ENABLE_PREFIX_MAPPING=YES
OTHER_SWIFT_FLAGS=$(inherited) -scanner-prefix-map <checkout>=/^src -scanner-prefix-map <DerivedData>=/^dd
```

A second checkout with an empty DerivedData then gets 146 of 146 cache hits on the sample and
builds in 3.0 s. It is slower than a relocated folder because every task still runs and replays
its result, and it does not carry the index.

`swift build`:

```
EnableSDKStatCaching=NO swift build --scratch-path <scratch> \
    -Xswiftc -cache-compile-job -Xswiftc -cas-path -Xswiftc <scratch>/cas \
    -Xswiftc -scanner-prefix-map -Xswiftc <scratch>=/^scratch \
    -Xswiftc -scanner-prefix-map -Xswiftc <checkout>=/^src
```

for the seed and for every checkout, each with its own paths. It was tried before the module
step existed and has a price the module step does not have:

- The checkout folders need **the same name under different parents** (`pool/a/App`,
  `pool/b/App`). Under caching a `.swiftmodule` records the cache keys of the modules it
  imports, and the key of a module of the root package contains the package name, which is the
  folder name. With numbered slots the first edit recompiled everything downstream: 577 compiles
  in MissionControl.
- Source paths in debug information, in `#filePath` and in test failure locations read
  `/^src/…`. In lldb, `settings set target.source-map /^src <checkout>` resolves them; code that
  finds files through `#filePath` does not. Mapping them back with `-debug-prefix-map` puts the
  paths into every module's key again.
- `EnableSDKStatCaching=NO` is required (Swift Build reads its user defaults from the
  environment); without it a cached compile fails with "stat cache file … not found".
- The cache adds 1.9 GB to MissionControl's 5.5 GB scratch folder.
