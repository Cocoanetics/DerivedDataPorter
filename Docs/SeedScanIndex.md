# Reusing a seed scan

`Relocation.prepareIndex(at:)` records, for every file of the seed, where a path
of the relocation may stand in it: each offset at which a beginning that a group of
the relocation's raw byte patterns shares, or a path hash, occurs. It also records
what kind of file it is (SQLite database, profile or other), whether it holds
coverage data and, in a precompiled module or header, where the bytes that packed
paths are searched by occur. Capture it while the seed is immutable, before
publishing the seed, and store it outside its build tree. Construct that
relocation from the captured seed to a representative destination with the same
slot layout. The index depends on the old patterns, not their replacement bytes.
It is a binary file (schema 2); an index written by 0.1.4 or earlier is not read,
and the relocation scans in full until the seed is indexed again.

Pass the index URL to `Relocation.run(indexAt:)` for each consumer. All requested
patterns, including path hashes, must be covered by the index. Missing, unreadable,
unsupported or incompatible indexes fall back to the full scan. Before using a
file's record, the consumer checks the original seed's inode, size, modification
and change times, and the clone's size and modification time. Hold the seed's read
lease throughout capture and consumption; these checks do not replace that lease.

A file whose record holds no offset, no coverage data and no packed path is not
opened at all. A file with offsets is mapped, and only the recorded offsets are
looked at, so only the pages around them are read: patching it costs its matches,
not its size, and a clone keeps sharing the blocks that are not written. Raw
occurrences are recorded without destination context or sibling exclusions, and
each recorded place is checked again with them, so a relocation finds exactly what
a full scan would find. A file that is not in the index, or that changed since it
was indexed, is scanned in full. SQLite databases are still patched through SQLite.
An in-place relocation does not consume an index.

The final check for leftover paths then reads only what can hold one: a file
patched at recorded places that is still as the patch step left it is looked at
around those places and the replacements written there, since a path it searches
for begins with a recorded pattern and can stand nowhere else. Files the index
showed to hold no path are skipped as before. A file scanned in full, without an
index or because it changed since, is checked the same way right after it is
patched: the scan that found its paths passed every place where one may begin and
records them as an index would. Every other file that was written, created or
changed is read in full. Files with coverage data, whose lists are written again
elsewhere in the file, are read in full too. `--verify-all` (`verifiesAll:`) reads
every patched or changed file in full, as earlier versions did.

`Report.scannedBytes` counts bytes mapped for plain pattern searches during file
patching and final verification, including repeated reads; pages read around
recorded places are not counted. It excludes index preparation, SQLite queries and
packed decoding. `patchedFiles`, `indexedFiles` and `recordedFiles` count patched
files, files the index let skip unopened, and files patched at recorded places.

File patching, leftover checks, source comparison and module-cache scans share a
process-wide utility queue with one worker per active processor, so that a single
relocation uses every core. Multiple relocations in a daemon share this
limit. It does not impose a cross-process limit on separate CLI invocations or
change the module compiler's existing scheduling.

Index preparation uses the same workers at background priority: while any other
job is running or waiting, it takes no worker, so a relocation that starts during
preparation is delayed by at most the chunks of 128 files it was already scanning.
The relocation's workers wait for those places instead of leaving it to fewer.
Preparation continues once no other job is left, and alone it uses every worker.

The CLI exposes the same operations:

```sh
# Supply the same path arguments to both commands. Index creation only reads the seed.
ddporter relocate <path arguments> --scan-index /cache/seed-index --prepare-index-only
ddporter relocate <path arguments> --scan-index /cache/seed-index
```

## MissionControl seed measurement (20 December 2026)

Measured the real `labs/MissionControl` seed at revision
`53973e7936a689d6a3caf7c7dfb6528a879087e3`: 227,398 files, 57,111,503,088
logical bytes. The SDK baseline was `b28d894`, including PR #9's Xcode path alias
fix. Each run cloned the seed to a fresh, equal-length destination. Source-time
alignment and module compilation were disabled in every run (`--no-source-times
--skip-modules`) to isolate relocation. Logs and irrelevant module caches were
removed by the normal relocation path, leaving 221,234 files for patching.

| Configuration | Total seconds | File patch step seconds | Plain-search bytes | Indexed scans skipped |
| --- | ---: | ---: | ---: | ---: |
| Original workers, no index (`b28d894`) | 208.035 | 165.987 | Not instrumented | 0 |
| Bounded workers, no index (`6dfd179`) | 311.776 | 255.537 | 69,421,607,285 | 0 |
| Bounded workers and index (`ed4e985`) | 96.716 | 54.709 | 26,450,130,839 | 144,347 |

Every completed run patched 71,563 files, made 7,120,681 replacements, renamed
30 files and reported zero leftover paths. The index reduced plain-search bytes
by 61.9%. Its one-time preparation took 134.130 seconds and recorded 145,309
negative files covering 43,032,123,762 bytes and 15 raw patterns (path hashes
included). Not every indexed file survives normal module-cache removal.

User plus system CPU time was 336.63 seconds without the index and 163.00 seconds
with it. These are single samples on a busy shared host, not a controlled latency
or daemon-CPU study. Bounding workers alone was slower in this sample. The final
run also avoids a filesystem lookup in directory basename extraction. The
results do not verify first-build latency, module refresh, five simultaneous
relocations, or post-deployment p50. Module/signature limitations reported by the
original run remained the same in both candidate runs.

For reproduction, use the same path arguments and a fresh destination for each
consumer run. Run once without `--scan-index`, prepare the index with
`--prepare-index-only`, then run with `--scan-index`. Record the CLI's timing and
scan lines plus `/usr/bin/time -lp`. Keep source-time alignment and module
refresh settings identical. Hold the seed's shared lease throughout preparation
and consumption, keep the index outside the seed, and remove only the benchmark's
own destination clones afterward.

The first benchmark discovered a missing source-database lookup before the
destination existed; the source-hash regression test now covers that case.
Repeated tree enumeration remains a separate cost tracked in
[issue #11](https://github.com/Cocoanetics/DerivedDataPorter/issues/11).

## Single-pass search (21 December 2026)

File patching and index preparation used to search a file once for each group of
patterns that begin alike (`memmem`), and once more for the `-` of path hashes
(`memchr`). Both now make one pass: each byte is looked up in a table of the bytes
a pattern or hash begins with, and only there the two-byte pair it starts. Every
group keeps its own resume position, so the matches are exactly those of the
previous per-group search; `AnchorScanTests` compares both on generated data at
every alignment, and the previous search remains for patterns shorter than two
bytes.

Measured on 23,949 randomly chosen files (1.63 GB) of a relocated
`labs/MissionControl` build folder (SwiftPM scratch and Xcode DerivedData), with
that worktree's and scratch's paths as the five patterns (three groups) and one
path hash. Each file was copied into memory first, so page faults are excluded;
thread CPU time over three rounds, release build:

| Search | Before (CPU s) | After (CPU s) | Speed-up | Results |
| --- | ---: | ---: | ---: | --- |
| File patching matches | 7.29 | 2.60 | 2.8x | 615,205 identical |
| Index preparation (any match) | 3.57 | 0.67 | 5.3x | 8,644 identical |

Over the whole folder (241,399 files, 57.56 GB, read through mappings on a host
at load average 28), both searches found the same 7,481,478 matches, but wall
time was bound by reading the files (0.2 to 0.3 GB/s) rather than by searching.
The gain is CPU: the cores a relocation occupies while compilers run. Vector
comparisons with Swift's `SIMD16<UInt8>` were measured too and were slower than
`memmem` (0.3 GB/s), so the scan stays scalar.
