# Investigation notes

## Pitfalls

**`clonefile` does not keep directory times.** Files keep their nanosecond mtimes, but every
cloned directory is stamped with the current time. llbuild tracks directories that are task
outputs (bundles, `.storyboardc`, frameworks, `.lproj`) by mtime, so storyboards, resource
copies and two links ran again until the times were restored from the original. In one
macOS app that concerned 2,182 directories and took the first build from 11 s to 5 s.

**Patching a SQLite file as bytes is not enough.** A value larger than a page continues on
overflow pages, and a path that straddles the boundary is invisible to a byte search. Patched
keys also no longer match the order of their index. And pages the database had already freed
can still contain old paths. Updating rows through SQLite and running `VACUUM` solves all three.

**Read-only files.** Many build products are not writable. The patcher makes them writable,
patches, and restores mode and mtime.

**Implicit modules are poison at another place, patched or not.** A precompiled module in an
implicit module cache names the cache and the working directory in packed form, six bits at a
time, where a search for bytes neither finds nor replaces them. sourcekitd then fails to load
the standard library, which looks like an empty index. Removing those files is correct; they
are a cache. The Swift modules beside them hold plain paths and stay where they name none that
moved.

**A check that searches like the patcher finds what the patcher found.** The check for
leftovers reported none while debug information still named folders relative to a common
parent, a precompiled module held a packed path and coverage data held compressed ones. They
showed only against a build made at the new place.

**Two builds from nothing are not equal.** Of the 30,055 files of two SwiftMCP builds at one
path 750 differed, and 60 more had a name of their own in each: times beside fingerprints,
identifiers of the plan, names of temporary folders, the order of entries. It takes two such
builds to tell what a relocated folder differs in on its own account.

**A name can hold a path.** C++ names a lambda after the file and line it stands at, and the
debug information finds names through tables of hashes. Replacing the path left 32 names of
BoringSSL under the wrong hash, see [How it works](How-It-Works.md).

**A name can be a key.** The profile of a test run holds the names of functions in plain
text, paths included, and finds each by a hash of it. With the paths replaced in a profile,
`llvm-cov` found 42,863 covered lines instead of 60,277 and said nothing. A file that is a
table over its own content is written again as a whole or left alone.

**A section is aligned from its own start.** The lists in coverage data are padded to a
multiple of eight bytes. Counted from the start of the file, that held in every linked product
and failed in 92 object files and members of static libraries, whose sections begin anywhere.

**Folders are compared at one path.** A folder relocated to one path and a folder relocated to
another differ in every file that holds a path, 9,038 of them in SwiftMCP, and none is a
finding. Relocate to the path in question and move the folder aside, as the audit does.

**The exit status after a pipe is the last command's.** `codesign -v <bundle> 2>&1 | head -3;
echo $?` prints the status of `head`. A test bundle that `codesign` rejects looked valid that
way.

**Every look at a file costs once more.** A second `open` per file, to tell a profile by its
first bytes, added 6.8 s of thread time over 27,000 files. The rewrite of 14,073 compressed
lists, which was suspected, took 0.4 s. One read of sixteen bytes now tells databases, profiles
and everything else apart.

**One run of the original is no baseline.** A relocated folder made a second plan one build
later than a native folder had. Built several times each, both went back and forth between the
same two plans, with the order in which Xcode got a plugin's results.

**The public sources are not the shipped version.** swift-build `main` computes shell
signatures differently and stores tasks differently from Xcode 27.2. The tag
`swift-6.3-RELEASE` matched. The same goes for the Swift driver's option table, where Xcode has
options the open-source table lacks.

**Build description IDs differ per location.** The second checkout creates its own
`<id>.xcbuilddata` on its first build. The relocated description is still needed, because it is
what the stored signatures are recomputed from.

**The checkout folder's name is an identity.** For a root Swift package the folder name ends
up in target and bundle identifiers, separate from any path. Found on DTFoundation, where the
relocated copy recompiled the whole test target with the trace reason `never-built`.

**A stale signature fails silently.** `xctest` exits without output when the kernel refuses a
bundle. `codesign --verify` on the binary tells; on a linker-signed bundle it complains about
missing resources even for a pristine one, so compare with the original.

**Check where the tests fail first.** `xcodebuild test` could not load any test bundle from the
external volume ("executable couldn't be located"), in the original checkout too.

**Hash-named files are not necessarily path-dependent.** The compiler response files
(`<hash>-common-args.resp`) keep their names across checkouts although their content contains
paths.

**A comment-only edit is not a fair test of linking.** A freshly compiled object file is not
byte-identical to a patched one, so the second checkout links once where the original does not.
Any real edit links in both.

**A volume that ignores case hides a wrong spelling.** A plugin's output folder that had been
renamed to `SwiftMCP-agent-02.output` was found by everything that opened
`swiftmcp-agent-02.output`. Only the sandbox profile of the plugin's command differed, because
it names the folder as the volume spells it, and that was enough to give the task another name.

**SwiftPM's caches depend on the shell.** Compiled manifests and plugins are keyed by every
environment variable, the working directory included. The same build from a script, from
another folder or with one more variable compiles them again, which took 10 s of a 19 s build in
MissionControl. Start both sides of a comparison the same way, and count the manifest compiles
in the log before blaming the relocation.

**The original can be the odd one.** B compiled two packages that A did not, with one compiler
flag less. The flag was nowhere in the patched data: A's build folder had kept Xcode's
description of those packages from its first build, and Xcode derives it differently from run to
run. A new build folder for A came out like B, and A's own folder with `Build` set aside lost
the flag for one of the two. Check what the original does from nothing before looking for the
difference in the copy.

## Techniques that worked

**Compare with two builds from nothing.** `Scripts/audit/audit.sh` builds one checkout,
relocates its folder and builds the second checkout from nothing twice, at the path the
relocated folder is made for. A difference counts only where the two native builds agree, or
where the relocated file has content of a kind that neither has. Erasing what is known to
differ, the names of precompiled modules, leaves what has to be explained.

**Ask which part of a file differs.** In a Mach-O file the section says most: `__debug_str`
alone is a name, `__swift_modhash` the compiler's own hash, `__text` would be code.
`Scripts/audit/sections.py` counts them.

**Let the formats' own tools verify.** `dwarfdump --verify` checks `__debug_names`. It does not
check the tables before DWARF 5; `Scripts/audit/name-tables.py` does, every name under its hash
and every bucket leading to its hashes. libIndexStore opens an index store and says which unit
a dependency names; `Scripts/audit/index-store.py` asks it for every one.

**Compare the two plans.** After its first build the relocated folder holds the patched plan
next to the one the build system made there. A task should have the same arguments and
environment in both manifests; where it does not, the relocation got something wrong. That is
how the folder above was found.

**Ask the reader of a format, with data from before the move.** `llvm-cov export` with the
relocated test binary and the profile of the original run has to give the original's counts
under the new paths. A new run cannot show that: where tests depend on timing, its counts
differ from run to run.

**Watch the processes when a program does not say it is done.** Xcode.app indexes in the
background and reports nothing. `Scripts/audit/xcode-watch.py` adds up what Xcode and its
helpers use of the processors until they fall quiet, and `Scripts/audit/snapshot.py` shows
which files they wrote meanwhile.

**Check a formula for a name against every name there is.** The formula for the names of
Xcode's own build folders was tried on all folders of a DerivedData location that record their
project: 131 of 132, see [Signatures](Signatures.md).

**Ask the build system why.** `defaults write com.apple.dt.XCBuild EnableBuildDebugging -bool YES`
makes the next build write `XCBuildData/build.trace`. Each rule that runs has a reason:
`signature-changed` (the stored signature differs), `invalid-value` (an output's file state
differs) or `input-rebuilt`. Remove the default afterwards.

**Compare predicted with actual.** Keep a copy of `build.db` after relocating, build, and
compare the signature column. The rules that differ are exactly the mispredicted formulas.

**Let the driver print its jobs.** `swiftc -driver-print-jobs` with the arguments from the task
store, and the SDK module folder pointed at an empty directory, prints every module compile
with its full command line. Comparing two checkouts shows which arguments carry a path.

**`clang -module-file-info <pcm>`** prints the options and imports recorded in a module, which
tells whether two differently named modules really differ.

**Use the stored value as the oracle.** No formula was trusted because the source said so. Each
one had to reproduce the value Xcode had written for the old paths. That is also what the tool
does at run time.

## Prior art

Bitrig describe the same approach for running parallel agents: an APFS clone of a recent
DerivedData into a checkout with a fixed-length name, byte-for-byte path replacement at
precomputed locations, recomputed task signatures and Swift driver hashes, signed binaries left
alone, and the seed refused when a signature cannot be reproduced. They report 2:30 for a cold
build against 22 s from a seed.
