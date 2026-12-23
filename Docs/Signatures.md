# Signatures

All formulas below reproduce the stored values bit for bit on Xcode 27.2. Sources: swift-llbuild
and swift-build (tag `swift-6.3-RELEASE`; `main` already differs), plus comparison against
databases Xcode wrote.

## llbuild rule signatures

`build.db` has `key_names(id, key)` and `rule_results(key_id, signature, value, …)`. The first
character of a key is the rule kind: `C` command, `N` node, `X` custom task created at run time,
`D`/`S` directory rules, `T` target.

The hash is LLVM's `hash_value` / `hash_combine` (the CityHash-derived one with the fixed seed
`0xff51afd7ed558ccd`), ported in `Hashing/LLVMHash.swift`.

| Rule | Signature |
| --- | --- |
| External command | `hash(name)`, combined with each input name, each output name, then the flags `allow-missing-inputs`, `allow-modified-outputs`, `always-out-of-date` |
| Other command | `combine(0, name)` |
| Node | `combine(0, isNotPlainFile)`, combined with the names of the commands that produce it |
| Shell or in-process task | the external-command value, combined with the task signature below as hex bytes |

## Swift Build task signatures

Swift Build adds its own signature to most commands: 32 hex characters of an MD5.

**Shell tasks** carry it in `manifest.json` as `signature`:

```
md5( arguments ‖ for each env: key 0⁸ value 0⁸ ‖ dependency-info paths ‖ dependency style
     ‖ "true" or "false" (unsafe to interrupt) ‖ additional signature data )
```

**In-process tasks** (file copies, auxiliary files, compiler drivers, linker, …) compute it at
run time from `task-store.msgpack`:

```
md5( action hash ‖ for each argument: argument 0⁸ ‖ for each env: key 0⁸ value 0⁸
     ‖ additional signature data )
```

`0⁸` is eight zero bytes. The entitlements task appends what the build is for to that MD5:
`launch`, `test`, `profile`, `archive`, or `<nil>` when the request names no purpose, as
`swift build` does. Two compiler specs remove arguments that do not affect outputs first:

- Swift: `-v`, `-index-store-path <v>`, `-index-unit-output-path <v>`, `-diagnostic-style=…`
- Clang: the same two index options, plus diagnostics formatting flags such as
  `-fmessage-length=`, `-fno-color-diagnostics`, `-fdiagnostics-show-note-include-stack`,
  `-fmodules-validate-once-per-build-session`

**Action hash.** Each task's action is serialized into the task store together with an MD5 of
itself: the MD5 of the action's payload with the hash field set to nil. Auxiliary-file actions
refer to their content by `attachments/<md5 of content>`, and that name replaces the path in the
hashed payload, so a patched attachment gets a new name and a new hash.

A relocation writes the new signatures into `build.db` only. The manifest keeps the MD5 of each
shell task for the old paths, the task store keeps each action's hash, and a patched attachment
keeps its name, until Swift Build plans the build again. So `ddporter` computes the old values
from the arguments and actions as they read now, not from those stored values, and accepts them
when they reproduce the signature in the database. A folder that was relocated before and not
built since is then relocated as completely as one built in place.

## The task store

`task-store.msgpack` is a MessagePack array of tasks, each an array of 25 fields. The ones that
matter: `[4]` rule info, `[5]` additional signature data, `[6]` arguments as `[kind, bytes]`,
`[8]` environment as `[[keys], [values]]`, `[9]` working directory, `[12]` action as
`[type code, payload]`.

Swift Build's MessagePack is not standard: the byte `0xe0` introduces a UInt8 instead of being
the fixed integer −32. A generic decoder loses sync on it.

## Swift driver arguments hash

`<module>-primary.priors` holds the driver's incremental state, including a 64-character hash.
If it differs, the driver discards the state and recompiles the whole module.

```
sha256( for each parsed option that affects incremental builds and is not an input:
        the option as the driver prints it, joined without separator )
```

Printing depends on the option kind: a flag prints its spelling, a separate or
joined-or-separate option prints `spelling + " " + shell-escaped value`, a joined option prints
the shell-escaped whole. The kinds and the "does not affect incremental build" attribute come
from swift-driver's option table, embedded as `SwiftDriverOptions.swift`. Xcode's driver has
options that the open-source table lacks (`-emit-localized-strings`,
`-emit-localized-strings-path`); those are added by hand.

A build folder keeps a plan for every kind of build that ran in it, and plans can give one
target different options: a `swift build` from MissionControl and one from a shell differ in the
`-Xcc -I` folders that pkg-config adds for the environment. Only the plan of the build that wrote
a record gives its hash, so `ddporter` offers each record the hashes of every plan that names it.
When the first plan listed claimed the record instead, a MissionControl scratch kept the old hash
in 26 of 331 records, and the next build compiled 432 sources of four modules where the original
compiles one.

The same reduction applies to compile tasks that run as a spawned process rather than inside
the build service, which is how C++ and assembler files are compiled: the `signature` in the
manifest is computed over the arguments without those that cannot change the output.

## Hashes of paths in file names

When two source files of one target share a base name (`http.c` in two folders), Swift Build
tells their outputs apart by appending the MD5 of the source file's absolute path:
`http-8dbbbfbed36242fff951ff3824f978a9.o`, and likewise the `.d`, `.dia` and `.o.scan` files.
After a move the build expects other names, finds no outputs, and compiles those files and
whatever links them again. In MissionControl that was 4 C files of libgit2, 13 Clang modules and
11 products.

`ddporter` reads the node names from `build.db` before it patches anything, collects every
`-<32 hex digits>` that ends a file's name or stands before its extension, and looks for a node
whose path has that MD5. Each match gives a pair of old and new hash. The pairs are replaced in
file names and inside files like the paths themselves.

One trace of the old hashes remains. A gate lists the outputs of the tasks that must run before
it in the order of those tasks' names, and the name of a compile task contains the hashed file
name. With other hashes two outputs can change places in a gate's list, which is part of the
gate's signature. `ddporter` predicts the signature for the old order, so such a gate runs once
more. A gate writes nothing and nothing follows from it. In MissionControl these are three gates
of libgit2, whose two `util.c` change places.

## SwiftPM plugin records

`swift build` compiles the plugins of a package into `<scratch>/plugins/cache`, Xcode into
`<DerivedData>/Build/Products/PluginExecutables`. Both write `<Plugin>-state.json` next to each:
the compiler's command line, the environment, a hash of the inputs and the result. A plugin is
compiled again when the hash differs.

```
sha256( the command line as Swift prints an array of strings
        + for every environment variable in the order of the names: name "=" value "\n"
        + the contents of the plugin's source files )
```

Xcode compiles plugins with an empty environment. For `swift build` the environment in the hash
is the complete one of the process that built. The record stores it without a few variables that
SwiftPM keeps out of its cache keys (`TERM`, `SSH_AUTH_SOCK` and some more), although they are
in the hash. `ddporter` takes those from its own environment and tries their combinations. If
none gives the stored hash, the record stays as it is and the plugin is compiled again.

The record of a `swift build` holds that environment in plain text, credentials included, and a
copy of the scratch folder carries it along.

## Names of plugin build commands

A build command of a build tool plugin becomes a task with a hash in its name,
`CustomTask <what it displays> <hash>`:

```
md5( for every argument: the argument, 0
     1
     for every environment variable in the order of the names: name, 0, value, 0
     1
     the working directory, 1
     for every input file: its path, 0
     1
     for every output file: its path, 0 )
```

`0` and `1` are 64-bit numbers. The arguments are the command as it runs, with the sandbox
profile in front that names the checkout and the output folder. The environment is that of a
script phase, about 500 build settings. All of it stands in the task's entry in llbuild's
manifest.

The profile names folders as the volume spells them. The plugin's output folder is therefore
renamed in the spelling it has, lowercase, even where the volume would find it under any other.

At a new place the task therefore has another name. llbuild has no result under that name and
runs the command, and what the command generates is compiled again. `ddporter` computes the hash
from the manifest entry and replaces it in the manifest, in the task store and in the names of
the build database, before it recomputes the rule signatures.

## Folder numbers of precompiled headers

A precompiled prefix header lies in
`PrecompiledHeaders/SharedPrecompiledHeaders/<number>/<header>.gch`. The number is a 64-bit
hash of a text, printed in decimal:

```
number = 0;  for every byte of the text:  number = number · 13 + byte     (overflow ignored)

text = join by "|":
       the arguments of a task that compiles with the header, up to its `-include`,
           without those that do not change what a header means
           and without the first `-index-store-path <value>`
       the path of the prefix header
       "SDK_PRODUCT_BUILD_VERSION=" + the build number of the SDK
```

Left out are `-v`, `-###`, `-H`, `-time`, `-save-temps`, `-w` and every `-W…`, the flags that
format diagnostics (`-fmessage-length…`, `-fmacro-backtrace-limit…`, `-f[no-]color-diagnostics`,
`-fdiagnostics-show-note-include-stack`), `-fvectorize`, `-flto`, `-f[no-]strict-aliasing`,
`-fmodules-autolink`, and what steers the module cache (`-fmodules-prune-interval…`,
`-fmodules-prune-after…`, `-fbuild-session-timestamp…`,
`-fmodules-validate-once-per-build-session`). The build number is `ProductBuildVersion` in the
SDK's `SystemVersion.plist`.

The arguments name the checkout and the build folder, so the folder has another number at
another place, see [How it works](How-It-Works.md). `ddporter` takes the arguments from the
task store. `Scripts/audit/header-numbers.py` computes the numbers of a task store, for another
place as well.

## Names of Xcode's own build folders

`xcodebuild -derivedDataPath` builds in the folder it is given. Xcode.app, and `xcodebuild`
without that option, choose a folder in the DerivedData location: `<name>-<28 letters>`. The
letters stand for the path of what is opened, a project, a workspace or the folder of a
package:

```
md5( the path ) as two 64-bit numbers, the first byte the most significant;
each written with 14 digits to the base 26, most significant first, a for 0 to z for 25
```

No relocation needs the letters. They name the folder Xcode will use for a checkout before
Xcode has opened it, which is where a relocated folder has to be, see [Index](Index.md).
`ddporter xcode-suffix <path>` prints them. Of 132 folders in one DerivedData location that
record what they were made for, the formula gives the name of 131; the one left belongs to a
project file and was not explained.

## Not reproducible

- **Build description ID.** The folder `<id>.xcbuilddata` is named by an MD5 over a JSON
  document of everything a build plan depends on: the signatures of the project description,
  the build parameters, versions of Xcode and its SDKs, and for Xcode builds the process
  environment. The document is not stored. A build in the new location therefore plans anew,
  as a build in the original does after a file was added or a setting changed. For an Xcode
  build of a package whose build tool plugin serves two targets, the ID also followed the order
  in which the plugin's results arrived, see [How it works](How-It-Works.md).
- **Names in Xcode's cache of project descriptions.** `PIFCache/project/PACKAGE@v12_hash=<32 hex
  digits>` holds Xcode's description of one package. One name was found with two different
  lists of targets, and the same package at another place under another name although only the
  paths in it differed. The hash therefore covers the place and not the targets. It is not the
  MD5 of the entry, of its path or of its identifier, and it covers something the entry does
  not hold: one folder had the same description, byte for byte, under two names. After a move
  Xcode sends every package's description again, see [How it works](How-It-Works.md).
- **`ProcessInfoPlistFile`.** Its action names an attachment by a path that contains the
  description ID. The task runs once per target and writes its output only if it changed, so
  nothing follows from it.
- **`CopySwiftLibs`.** Swift Build passes this task its three or four environment variables in
  the order of a Swift dictionary, which differs from process to process. The order is kept in
  the plan and is part of the signature. The task runs again with every plan whose order came
  out differently from that of the plan before, in the original as well. It finds the
  libraries in place and leaves them.

Module context hashes are not computed either. `ddporter` asks the Swift driver for them; see
[Modules](Modules.md).
