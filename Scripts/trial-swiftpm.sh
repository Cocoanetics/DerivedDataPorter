#!/bin/zsh
# usage: trial-swiftpm.sh <id> <repository> [swift build arguments…]
#        In the arguments @SCRATCH@ and @CHECKOUT@ stand for the scratch folder and checkout of each side.
#
# The same trial as trial-tests.sh for `swift build`: builds a package and its tests in checkout A
# into a scratch folder, relocates the scratch folder for checkout B and builds there. Prints the
# time and the compile and link steps of each build. TRIAL_TESTS=1 also runs `swift test` in B.
# TRIAL_EDIT=<source file> appends a comment to that file in A and in B and builds both again.
# Environment variables reach `swift build`, e.g. EnableSDKStatCaching=NO, see Docs/Modules.md.
#
# Checkouts are $TRIAL_ROOT/<id>/a/<name> and .../b/<name>, as trial-tests.sh creates them; the
# scratch folders are $TRIAL_SCRATCH/<id>-sp-a and -b.
set -u
ID=$1; REPO=$2; shift 2
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}; DATA=${TRIAL_SCRATCH:-/Volumes/SSD/SwiftPM/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
A=$ROOT/$ID/a/${REPO:t}; B=$ROOT/$ID/b/${REPO:t}
# TRIAL_FOLDERS=slots: numbered slots in one flat folder, as MissionControl keeps its worktrees.
[[ ${TRIAL_FOLDERS:-same} == slots ]] && { A=$ROOT/slots/${REPO:t}-agent-01; B=$ROOT/slots/${REPO:t}-agent-02 }
SA=$DATA/$ID-sp-a; SB=$DATA/$ID-sp-b
# TRIAL_NESTED=1: the scratch folder is .build inside each checkout.
[[ -n ${TRIAL_NESTED:-} ]] && { SA=$A/.build; SB=$B/.build }

build() {  # <checkout> <scratch folder> <label>
    local log=$DATA/$ID-sp-$3.log
    local arguments=("${@:4}")
    arguments=("${(@)arguments//@SCRATCH@/$2}"); arguments=("${(@)arguments//@CHECKOUT@/$1}")
    ( cd $1 && /usr/bin/time -p swift build --build-tests -v --scratch-path $2 "${arguments[@]}" > $log 2>&1 )
    local seconds=$(grep '^real' $log | awk '{print $2}')
    local verdict=$(grep -E '^(Build complete|error:)' $log | tail -1 | cut -c1-40)
    local tasks=$(grep -E '^(Compile|Link|Linking|Precompile|Generate) ' $log | awk '{print $1}' | sort | uniq -c \
        | awk '{printf "%s %s, ", $1, $2}')
    printf '%-9s %7ss  %-28s %s\n' $3 "$seconds" "${verdict:-NO VERDICT}" "${tasks:-no compile or link}"
}

if [[ ! -d $A ]]; then
    mkdir -p ${A:h} ${B:h}
    git clone -q --local --no-hardlinks $REPO $A || exit 1
fi
mkdir -p $DATA
rm -rf $B $SA $SB
cp -c -R $A $B

echo "== $ID (swift build $*)"
build $A $SA a-clean "$@"
build $A $SA a-again "$@"
$PORTER relocate --from-worktree $A --to-worktree $B --from-scratch-path $SA --to-scratch-path $SB > $DATA/$ID-sp-relocate.log 2>&1
grep -E '^(signatures|swift driver|modules|plugins|leftovers|total|Error|  left alone)' $DATA/$ID-sp-relocate.log | cut -c1-300
build $B $SB b-seeded "$@"
build $B $SB b-again "$@"
if [[ -n ${TRIAL_EDIT:-} ]]; then
    for side in a b; do
        [[ $side == a ]] && { checkout=$A; scratch=$SA } || { checkout=$B; scratch=$SB }
        echo "// trial edit" >> $checkout/$TRIAL_EDIT
        build $checkout $scratch $side-edit "$@"
        git -C $checkout checkout -q -- $TRIAL_EDIT
    done
fi
if [[ -n ${TRIAL_TESTS:-} ]]; then
    arguments=("$@"); arguments=("${(@)arguments//@SCRATCH@/$SB}"); arguments=("${(@)arguments//@CHECKOUT@/$B}")
    ( cd $B && swift test --skip-build --scratch-path $SB "${arguments[@]}" > $DATA/$ID-sp-b-tests.log 2>&1 )
    echo "tests     exit $? | $(grep -E 'Test run with|Executed [0-9]+ tests' $DATA/$ID-sp-b-tests.log | tail -2 | cut -c1-120 | tr '\n' ' ')"
fi
