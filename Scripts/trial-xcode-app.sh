#!/bin/zsh
# usage: trial-xcode-app.sh <repository> <package name> <scheme> <source file> [<slot>]
#
# What Xcode.app does with a relocated index.
#
# Xcode.app keeps what it builds and indexes in its DerivedData location, in folders it names
# itself: <name>-<letters>, the letters standing for the path of what is opened. For a package
# in a checkout folder of another name there are two, one named after the folder (Build,
# SourcePackages) and one named after the package (Index.noindex, where Xcode also builds for
# its index). `ddporter xcode-suffix` gives the letters, so both folders of checkout B can be
# made before Xcode has opened it. Each is relocated with the other as --from-other.
#
# The package is built in checkout A with xcodebuild and opened in Xcode.app, which adds the
# index of everything the build did not compile. Then the two folders are relocated for
# checkout B, B is opened, and <source file> is opened in it. For each step:
#
#   audit/xcode-watch.py   how long Xcode and its helpers are busy, and what that costs
#   audit/snapshot.py      which files they wrote
#
# and at the end audit/index-store.py and audit/xcode-index.py read what B's index holds.
#
# If A's folders exist, A is taken as it is: built, and opened in Xcode once. The slot of B is
# 02 unless given. The script needs a session at the screen: it opens windows in Xcode.app and
# closes none, and Xcode shows its own questions about macros and plugins of a package it has
# not seen. Nothing else should build meanwhile. The folders in DerivedData are in use until
# Xcode is quit; the script removes nothing.
set -u
REPO=$1; PACKAGE=$2; SCHEME=$3; FILE=$4; SLOT=${5:-02}
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
HERE=${0:A:h}
DD=${TRIAL_DERIVED_DATA:-$(defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation 2>/dev/null)}
DD=${${DD:-$HOME/Library/Developer/Xcode/DerivedData}%/}
A=$ROOT/slots/${REPO:t}-agent-01; B=$ROOT/slots/${REPO:t}-agent-$SLOT
OUT=$DD/Porter/xcode-app-$SLOT
FIXED=(env -i HOME=$HOME PATH=$PATH TMPDIR=$TMPDIR)

mkdir -p ${A:h} $OUT
[[ -d $A ]] || git clone -q --local --no-hardlinks $REPO $A || exit 1
[[ -d $B ]] || git clone -q --local --no-hardlinks $A $B || exit 1
LA=$($PORTER xcode-suffix $A); LB=$($PORTER xcode-suffix $B)
FA=$DD/${A:t}-$LA; PA=$DD/$PACKAGE-$LA; FB=$DD/${B:t}-$LB; PB=$DD/$PACKAGE-$LB
for folder in $FB $PB; do
    [[ -e $folder ]] && { echo "$folder exists"; exit 1 }
done

watch() {  # <label> <seconds> <quiet seconds> <folder>…, after something was opened
    local label=$1
    $HERE/audit/xcode-watch.py $OUT/$label.watch "${@:2}"
    echo "$label: $(tail -1 $OUT/$label.watch)"
}

if [[ ! -d $FA ]]; then
    echo "## A, built and opened"
    ( cd $A && /usr/bin/time -p $FIXED xcodebuild build-for-testing -scheme $SCHEME -destination platform=macOS \
        -skipPackagePluginValidation -skipMacroValidation > $OUT/a-build.log 2>&1 )
    grep -qE '^\*\* TEST BUILD SUCCEEDED' $OUT/a-build.log || { echo "the build failed, see $OUT/a-build.log"; exit 1 }
    echo "a-build: $(grep '^real' $OUT/a-build.log | tail -1 | awk '{print $2}') s"
    [[ -d $FA ]] || { echo "the build did not use $FA"; exit 1 }
    $HERE/audit/snapshot.py $FA $PA > $OUT/a-built.snapshot
    open -a Xcode $A --args -ApplePersistenceIgnoreState YES
    watch a-open 2400 90 $FA $PA
    $HERE/audit/snapshot.py $FA $PA > $OUT/a-opened.snapshot
    $HERE/audit/snapshot.py --diff $OUT/a-built.snapshot $OUT/a-opened.snapshot 7 | sed "s|$DD/||"
    open -a Xcode $A/$FILE
    watch a-file 900 40 $FA $PA
fi
[[ -d $PA ]] || { echo "$PA is missing: has Xcode opened $A?"; exit 1 }

echo "## relocation"
sync
$FIXED $PORTER relocate --from-worktree $A --to-worktree $B --from-derived-data $FA --to-derived-data $FB \
    --from-other $PA --to-other $PB > $OUT/relocate-build.log 2>&1
$FIXED $PORTER relocate --from-worktree $A --to-worktree $B --from-derived-data $PA --to-derived-data $PB \
    --from-other $FA --to-other $FB > $OUT/relocate-index.log 2>&1
for log in $OUT/relocate-build.log $OUT/relocate-index.log; do
    grep -E '^(patch|signatures|modules|index|leftovers|total|Error|  note)' $log | cut -c1-300
done
[[ -d $FB && -d $PB ]] || exit 1

echo "## B, opened"
$HERE/audit/snapshot.py $FB $PB > $OUT/b-relocated.snapshot
open -a Xcode $B --args -ApplePersistenceIgnoreState YES
watch b-open 2400 90 $FB $PB
$HERE/audit/snapshot.py $FB $PB > $OUT/b-opened.snapshot
$HERE/audit/snapshot.py --diff $OUT/b-relocated.snapshot $OUT/b-opened.snapshot 7 | sed "s|$DD/||"

echo "## B, a source file opened"
open -a Xcode $B/$FILE
watch b-file 900 40 $FB $PB
$HERE/audit/snapshot.py $FB $PB > $OUT/b-file.snapshot
$HERE/audit/snapshot.py --diff $OUT/b-opened.snapshot $OUT/b-file.snapshot 7 | sed "s|$DD/||"

echo "## B's index"
$HERE/audit/index-store.py $PB/Index.noindex/DataStore
$HERE/audit/xcode-index.py $PB/Index.noindex $B $A
echo "Xcode has windows on $A and $B. Its folders in $DD are in use until it is quit:"
print -l $FA $PA $FB $PB
