#!/bin/zsh
# usage: trial-sibling.sh <id> <sibling folder name> [<checkout folder name> <copy folder name>]
#
# A folder beside the checkout whose name begins with the checkout's name, and which does not move.
#
# Makes a package in $TRIAL_ROOT/<id>/AppA that depends on the package ../<sibling>, a Swift target
# on top of a C target. Builds it with `swift build`, relocates the scratch folder for the copy
# AppB and builds there. With the sibling named AppAShared its path begins like the checkout's;
# with any other name, Shared for one, the same trial is what to compare with. The two folder names
# can be given, e.g. App-agent-01 and App-agent-02 with the sibling App-agent-01-shared.
#
# Prints the time and the compile and link steps of each build, and how many files of the new
# scratch folder mention the sibling: as many as in the original if it was left alone, and none
# under the name it would have beside the copy.
#
# TRIAL_FOLDERS=parents: the checkouts are a/<name> and b/<name>, and each has a sibling of its
# own beside it. There the new scratch folder has to mention the one beside the copy.
#
# The folders are $TRIAL_ROOT/<id> and $TRIAL_SCRATCH/<id>-a and -b; the script removes nothing
# and ends if one of them exists.
set -u
ID=$1; SIBLING=$2; OLD=${3:-AppA}; NEW=${4:-AppB}
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}; DATA=${TRIAL_SCRATCH:-/Volumes/SSD/SwiftPM/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
A=$ROOT/$ID/$OLD; B=$ROOT/$ID/$NEW; S=$ROOT/$ID/$SIBLING
# Where the new scratch folder has to mention the sibling, and where it must not.
STAYS=$S; GONE=
[[ $SIBLING == $OLD* ]] && GONE=$ROOT/$ID/$NEW${SIBLING#$OLD}
if [[ ${TRIAL_FOLDERS:-same} == parents ]]; then
    A=$ROOT/$ID/a/$OLD; B=$ROOT/$ID/b/$OLD; S=$ROOT/$ID/a/$SIBLING
    STAYS=$ROOT/$ID/b/$SIBLING; GONE=$S
fi
SA=$DATA/$ID-a; SB=$DATA/$ID-b
FIXED=(env -i HOME=$HOME PATH=$PATH TMPDIR=$TMPDIR)
for folder in $ROOT/$ID $SA $SB; do
    [[ -e $folder ]] && { echo "$folder exists"; exit 1 }
done

mkdir -p $A/Sources/Tool $S/Sources/Shared $S/Sources/CShared/include $DATA
cat > $A/Package.swift <<EOF
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "App",
    dependencies: [.package(path: "../$SIBLING")],
    targets: [.executableTarget(name: "Tool", dependencies: [.product(name: "Shared", package: "$SIBLING")])]
)
EOF
cat > $A/Sources/Tool/main.swift <<'EOF'
import Shared

print(answer())
EOF
cat > $S/Package.swift <<'EOF'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Shared",
    products: [.library(name: "Shared", targets: ["Shared"])],
    targets: [.target(name: "CShared"), .target(name: "Shared", dependencies: ["CShared"])]
)
EOF
cat > $S/Sources/CShared/include/cshared.h <<'EOF'
int shared_answer(void);
EOF
cat > $S/Sources/CShared/cshared.c <<'EOF'
#include "cshared.h"

int shared_answer(void) { return 42; }
EOF
cat > $S/Sources/Shared/Shared.swift <<'EOF'
import CShared

public func answer() -> Int { Int(shared_answer()) }
EOF
if [[ ${TRIAL_FOLDERS:-same} == parents ]]; then cp -c -R ${A:h} ${B:h}; else cp -c -R $A $B; fi

build() {  # <checkout> <scratch folder> <label>
    local log=$DATA/$ID-$3.log
    ( cd $1 && /usr/bin/time -p $FIXED swift build -v --scratch-path $2 > $log 2>&1 )
    local seconds=$(grep '^real' $log | awk '{print $2}')
    local verdict=$(grep -E '^(Build complete|error:)' $log | tail -1 | cut -c1-60)
    local tasks=$(grep -E '^(Compile|Link|Linking|Precompile|Generate) ' $log | awk '{print $1}' | sort | uniq -c \
        | awk '{printf "%s %s, ", $1, $2}')
    printf '%-9s %7ss  %-28s %s\n' $3 "$seconds" "${verdict:-NO VERDICT}" "${tasks:-no compile or link}"
}

mentions() {  # <path> <scratch folder>: how many files mention the path, packed spellings included
    $FIXED $PORTER check --path $1 $2 | head -1 | awk '{print $1}'
}

echo "== $ID: $A depends on ../$SIBLING, relocated for $B"
build $A $SA a-clean
build $A $SA a-again
sync
$FIXED $PORTER relocate --from-worktree $A --to-worktree $B --from-scratch-path $SA --to-scratch-path $SB \
    > $DATA/$ID-relocate.log 2>&1
grep -E '^(patch|signatures|swift driver|modules|leftovers|total|Error|  left alone|  note)' $DATA/$ID-relocate.log \
    | cut -c1-300
echo "files that mention $STAYS: $(mentions $STAYS $SB); $S in the original: $(mentions $S $SA)"
[[ -n $GONE ]] && echo "files that mention $GONE: $(mentions $GONE $SB)"
build $B $SB b-seeded
build $B $SB b-again
echo "the tool says: $($SB/out/Products/Debug/Tool 2>&1 | head -1)"
