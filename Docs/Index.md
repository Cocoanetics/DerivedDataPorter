# Index data

## Index store

The index store (`Index.noindex/DataStore` in DerivedData, `index/store` in a SwiftPM scratch
folder) has record files, which are content-addressed and contain no paths, and unit files, one
per compiled output.

A unit file is named `<file name>-<hash>`, where the hash is XXH3-64 (seed 0) of the output path
in base 36. Which path that is depends on who built it:

| Producer | Output path | Rename needed |
| --- | --- | --- |
| Xcode, project sources | relative to the build folder | no |
| Xcode, SDK modules and `.swiftinterface` units | absolute | yes |
| sourcekit-lsp background indexing | absolute, `<source path>.o` | yes |

The path is stored inside the unit file. `ddporter` finds it there after patching, checks that
the old spelling hashes to the current file name, and renames the file to the hash of the new
spelling.

The unit of a precompiled module is asked for under more than one name. The units that depend
on it name it as it was called when they were written, and they are not written again. The
module step gives the module a new name and leaves the old one as a link, and a compiler asks
for the unit of the path it was given. Such a unit therefore keeps its old name and gets every
further one, as links to one file: 200 further names beside 138 renamed units in SwiftMCP. An
older unit that has such a name from an earlier stay at the place is replaced.

libIndexStore reads a relocated store like one that was built in place
(`Scripts/audit/index-store.py`). For SwiftMCP's store after `swift build`:

| | relocated | built from nothing |
| --- | --- | --- |
| Units, all readable | 2,199 | 1,999 |
| Dependencies on units | 9,424 | 8,859 |
| of them without a unit | 1,089 | 1,089 |
| Records, all readable | 4,206 | 4,206 |
| Files named | 4,706 | 4,706 |
| of them not on disk | 0 | 0 |

The 200 units more are the further names. The dependencies without a unit are those on the
Swift modules of the package's own targets, which have none in any store; before the links
existed a relocated store had more.

## IndexStoreDB

`index/db/v13` is an LMDB database that IndexStoreDB derives from the store, keyed by path
hashes. Re-keying it would be possible, but it is a cache: when it is missing, it is rebuilt
from the unit and record files on open. `ddporter` deletes it.

## sourcekit-lsp

Tested with a small package whose index lives in sourcekit-lsp's own scratch folder.

| | index ready | references answered |
| --- | --- | --- |
| cold | 5.1–5.2 s | 5.2–5.3 s |
| warm, same checkout | 0.72 s | 0.78 s |
| relocated, first start | 0.76 s | 2.2 s |
| relocated, second start | 0.73 s | 0.79 s |

The answers are identical to those of a native index, and no index-store file is rewritten in
the new checkout. `Scripts/lsp-probe.py <package> <file> <line> <column>` reproduces this.

sourcekit-lsp prepares a package with a build of its own, and that build's module cache holds
the standard library, compiled from its interface, where the toolchain has no prebuilt module
that fits. While `ddporter` dropped every cached module, the first start in the new checkout
compiled it again: 14.1 s until references were answered, on a day when a cold start took
15.5 s. Cached Swift modules that name no moved path are kept since, and the same start takes
1.0 s. See [Modules](Modules.md).

## Xcode.app

`xcodebuild -derivedDataPath` keeps everything in the folder it is given. Xcode.app chooses its
folders itself, `<name>-<letters>` in its DerivedData location, where the letters stand for the
path of what is opened; `ddporter xcode-suffix <path>` prints them, see
[Signatures](Signatures.md). For a package in a checkout folder of another name it uses two:

| Folder | Holds |
| --- | --- |
| `<checkout folder>-<letters>` | `Build`, `SourcePackages`, `Logs` |
| `<package>-<letters>` | `Index.noindex` with the index store `DataStore`, the database `UniDB` that Xcode derives from it, and `Build`, a build folder of its own in which Xcode prepares what its index needs |

Each names the other, so each is relocated with the other as a further path, into the folders
Xcode will use for the new checkout:

```
ddporter relocate --from-worktree <A> --to-worktree <B> \
    --from-derived-data <DD>/<folder A>-<letters A> --to-derived-data <DD>/<folder B>-<letters B> \
    --from-other <DD>/<package>-<letters A> --to-other <DD>/<package>-<letters B>
ddporter relocate --from-worktree <A> --to-worktree <B> \
    --from-derived-data <DD>/<package>-<letters A> --to-derived-data <DD>/<package>-<letters B> \
    --from-other <DD>/<folder A>-<letters A> --to-other <DD>/<folder B>-<letters B>
```

The build folder inside `Index.noindex` is treated like any other: its signatures are
recomputed, its modules renamed. The database in `UniDB` is dropped like IndexStoreDB, and
Xcode makes it anew from the store when it opens the checkout.

Xcode says nowhere when it is done, so the trial watches how much of the processors Xcode and
its helpers use until they have been quiet for 90 s, 40 s after a file was opened, and which
files they write. One sample of less than a whole core among quiet ones does not end the
quiet: an idle Xcode with several windows does something about once a minute. SwiftMCP on 12
cores, `Scripts/trial-xcode-app.sh`:

| Step | Until quiet | Processor time | What happens |
| --- | --- | --- | --- |
| A built with `xcodebuild` | 90 s | | 1,998 index units |
| A opened in Xcode | 489 s | 693 core-seconds | 1,439 units more, 6,752 files added |
| `ddporter relocate`, both folders | 24.9 s and 3.6 s | | 130 units renamed, 83 further names |
| B opened in Xcode | 29.5 s | 62 core-seconds | no unit written; the database is made |
| A source file opened in A | | 5.6 core-seconds | |
| The same file opened in B | | 1.6 core-seconds | no compiler runs |

libIndexStore reads B's store after that: 3,437 units under 3,520 names, each one readable.
The database Xcode made for B names every one of the 3,437 unit files and the original checkout
nowhere (`Scripts/audit/xcode-index.py`).

Two things had to change for the last row. While `Index.noindex` was patched as files only,
opening the source file in B cost 45.9 core-seconds: Xcode built the package's macro plugin
and its modules again in the build folder of its index. And the module step ran no driver for
a checkout Xcode had never opened, see [Modules](Modules.md).

Not verified: what Xcode shows. Jumping to a definition, finding callers and completing code
need a look at the screen, which this trial did not have. Nor was B closed and opened a second
time, to tell how much of the 29.5 s every open costs.
