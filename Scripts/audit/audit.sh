#!/bin/zsh
# usage: audit.sh <id> <repository> swift
#        audit.sh <id> <repository> xcode <scheme>
#
# Compares a relocated build folder with builds made from nothing at the same place.
#
# The package is built in checkout A, the build folder is relocated to checkout B, and B is
# built from nothing twice at the very path the relocated folder is made for. Two builds from
# nothing differ from each other, so only two of them show which differences of the relocated
# folder are its own. Then:
#
#   grep               whether an old path or the old folder name is left as bytes,
#   packed-paths.py    or a path packed as precompiled modules keep them
#   compare.py         every file of the three folders, with a verdict per file
#   sections.py        which parts of the differing Mach-O files differ
#   name-tables.py     whether every name of the debug info lies under its hash
#   database.py        llbuild's rules, their signatures and values
#   driver-records.py  the Swift driver's records of each target
#   index-store.py     whether the index opens and what it names exists
#
# Checkouts are the slots $TRIAL_ROOT/slots/<name>-agent-01 and -02, cloned from the repository,
# which is never modified. Build folders are $TRIAL_DATA/<id>-a for A and, all three made for
# the path $TRIAL_DATA/<id>-b and then set aside, <id>-b.relocated, <id>-b.native1 and
# <id>-b.native2. Logs and reports go to $TRIAL_DATA/<id>-audit. Nothing is removed at the end:
# the four folders are needed to look into what the reports list, and builds.sh builds in two
# of them.
#
# Every build and the relocation run with an environment of three variables. A build folder
# keeps the environment of the processes that built it, and the reports quote file contents.
#
# Xcode builds the scheme for testing. TRIAL_ACTION=build builds a scheme that has no tests.
set -u
ID=$1; REPO=$2; KIND=$3; SCHEME=${4:-}
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
HERE=${0:A:h}
A=$ROOT/slots/${REPO:t}-agent-01; B=$ROOT/slots/${REPO:t}-agent-02
FIXED=(env -i HOME=$HOME PATH=$PATH TMPDIR=$TMPDIR)
if [[ $KIND == swift ]]; then
    DATA=${TRIAL_DATA:-/Volumes/SSD/SwiftPM/Porter}
    FROM=--from-scratch-path; TO=--to-scratch-path; INSIDE=out; STORE=out
else
    [[ -n $SCHEME ]] || { echo "xcode needs a scheme"; exit 1 }
    DATA=${TRIAL_DATA:-/Volumes/SSD/Xcode/DerivedData/Porter}
    FROM=--from-derived-data; TO=--to-derived-data; INSIDE=Build; STORE=Index.noindex/DataStore
fi
FA=$DATA/$ID-a; FB=$DATA/$ID-b; OUT=$DATA/$ID-audit
DATABASE=$INSIDE/Intermediates.noindex/XCBuildData/build.db

build() {  # <checkout> <build folder> <label>
    local log=$OUT/$3.log
    if [[ $KIND == swift ]]; then
        ( cd $1 && /usr/bin/time -p $FIXED swift build --build-tests --scratch-path $2 > $log 2>&1 )
        grep -q '^Build complete' $log || { echo "$3 failed, see $log"; exit 1 }
    else
        ( cd $1 && /usr/bin/time -p $FIXED xcodebuild ${TRIAL_ACTION:-build-for-testing} -scheme $SCHEME \
            -destination platform=macOS -derivedDataPath $2 -skipPackagePluginValidation -skipMacroValidation > $log 2>&1 )
        grep -qE '^\*\* (TEST )?BUILD SUCCEEDED' $log || { echo "$3 failed, see $log"; exit 1 }
    fi
    echo "$3: $(grep '^real' $log | tail -1 | awk '{print $2}') s"
}

for folder in $FA $FB $FB.relocated $FB.native1 $FB.native2; do
    [[ -e $folder ]] && { echo "$folder exists"; exit 1 }
done
mkdir -p ${A:h} $OUT
[[ -d $A ]] || git clone -q --local --no-hardlinks $REPO $A || exit 1
[[ -d $B ]] || git clone -q --local --no-hardlinks $REPO $B || exit 1

echo "## builds"
build $A $FA a
sync
$FIXED $PORTER relocate --from-worktree $A --to-worktree $B $FROM $FA $TO $FB > $OUT/relocate.log 2>&1
grep -E '^(patch|signatures|swift driver|modules|plugins|headers|index|source times|leftovers|coverage|total|Error|  note)' \
    $OUT/relocate.log | cut -c1-300
[[ -d $FB ]] || exit 1
mv $FB $FB.relocated
build $B $FB native1
mv $FB $FB.native1
build $B $FB native2
mv $FB $FB.native2

echo "## old paths in the relocated folder"
# The relocation's own check searches as the patcher does. These two searches do not: one for the
# old paths and the old folder name in the spellings a build derives from it, one for packed paths.
grep -rlaF -e $A -e $FA -e ${A:t} -e ${(L)A:t} -e ${${A:t}//-/_} -e ${${(L)A:t}//-/_} $FB.relocated > $OUT/old-paths.txt
echo "files that hold an old path or the old folder name: $(wc -l < $OUT/old-paths.txt | tr -d ' ')"
head -5 $OUT/old-paths.txt
$HERE/packed-paths.py $FB.relocated $A $FA
echo "## every file"
$HERE/compare.py $FB.relocated $FB.native1 $FB.native2 $OUT/files.tsv "${FA:t}=${FB:t}" "${A:t}=${B:t}" > $OUT/files.txt
head -2 $OUT/files.txt; tail -1 $OUT/files.txt
echo "## Mach-O files that differ"
$HERE/sections.py $OUT/files.tsv $FB.relocated $FB.native1
echo "## name tables of the debug info"
$HERE/name-tables.py $FB.relocated $FB.native1
echo "## build database"
$HERE/database.py $FB.relocated/$DATABASE $FB.native1/$DATABASE $FB.native2/$DATABASE "$FB=$FB.relocated" "$FB=$FB.native1"
echo "## Swift driver records"
$HERE/driver-records.py $FB.relocated $FB.native1 $FB.native2 $B
echo "## index store"
for which in relocated native1; do
    # The index names files by the path the folder was made for, so it is read there.
    mv $FB.$which $FB
    echo "$which:"; $HERE/index-store.py $FB/$STORE
    mv $FB $FB.$which
done
echo "the table per kind of file is in $OUT/files.txt, the verdict per file in $OUT/files.tsv"
