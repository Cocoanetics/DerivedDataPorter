#!/bin/zsh
# usage: trial-tests.sh <id> <repository> <scheme> [destination]
#
# Proves that a relocated build folder is usable, not just up to date: runs a project's unit
# tests in checkout A, relocates A's DerivedData to checkout B (an APFS clone of A), and runs
# the tests again in B. Prints build time, the build tasks that ran and the test totals per step.
#
# <id> names the trial. The checkouts are $TRIAL_ROOT/<id>/a/<name> and .../b/<name>: the same
# folder name under different parents, because a root package's folder name is its identity and
# its Swift package name. TRIAL_FOLDERS=differ uses $TRIAL_ROOT/<id>-a and <id>-b instead, to
# see what a differing folder name costs, and TRIAL_FOLDERS=slots uses numbered slots in one
# folder, $TRIAL_ROOT/slots/<name>-agent-01 and -02. Build folders are $TRIAL_DATA/<id>-dd-a and -b.
# The repository is cloned, never modified. Any *.xcodeproj in the clone is removed when the
# repository is also a Swift package, so that xcodebuild builds the package.
# Tests run after the clean and the seeded build; TRIAL_TESTS=all runs them after every build,
# TRIAL_TESTS=none never. TRIAL_EDIT=<source file> appends a comment to that file in A and in B
# and builds both again. TRIAL_SHARED=1 keeps the SDK modules of A and B in one folder, see
# Docs/Modules.md.
set -u
ID=$1; REPO=$2; SCHEME=$3; DEST=${4:-platform=macOS}
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}; DATA=${TRIAL_DATA:-/Volumes/SSD/Xcode/DerivedData/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
if [[ ${TRIAL_FOLDERS:-same} == differ ]]; then
    A=$ROOT/$ID-a; B=$ROOT/$ID-b
elif [[ ${TRIAL_FOLDERS:-same} == slots ]]; then
    # One flat folder of numbered slots, as MissionControl keeps its worktrees.
    A=$ROOT/slots/${REPO:t}-agent-01; B=$ROOT/slots/${REPO:t}-agent-02
else
    A=$ROOT/$ID/a/${REPO:t}; B=$ROOT/$ID/b/${REPO:t}
fi
DDA=$DATA/$ID-dd-a; DDB=$DATA/$ID-dd-b; SHARED=$DATA/$ID-shared
SETTINGS=()
[[ -n ${TRIAL_SHARED:-} ]] && SETTINGS=(SDK_STAT_CACHE_DIR=$SHARED SDK_EXPLICIT_MODULES_OUTPUT_PATH=$SHARED/SDKExplicitPrecompiledModules)

# Builds the tests, then runs every test bundle. On macOS the bundles are run with `xctest`
# directly: the test runner that `xcodebuild test` starts may not read an external volume
# ("executable couldn't be located"), which has nothing to do with relocation.
run_tests() {  # <checkout> <build folder> <label>
    local log=$DATA/$ID-$3.log tests=$DATA/$ID-$3.tests.log
    ( cd $1 && /usr/bin/time -p xcodebuild build-for-testing -scheme $SCHEME -destination $DEST -derivedDataPath $2 \
        -skipPackagePluginValidation -skipMacroValidation $SETTINGS > $log 2>&1 )
    local seconds=$(grep '^real' $log | awk '{print $2}')
    local verdict=$(grep -E '^\*\* TEST BUILD (SUCCEEDED|FAILED)' $log | tail -1 | sed -E 's/\*\* TEST (.*) \*\*/\1/')
    local tasks=$(grep -E '^(SwiftCompile|CompileC|Ld|SwiftExplicitDependencyGeneratePcm|PrecompileModule|SwiftEmitModule) ' $log \
        | awk '{print $1}' | sort | uniq -c | awk '{printf "%s %s, ", $1, $2}')
    printf '%-9s build %6ss %-15s %s\n' $3 "$seconds" "${verdict:-NO VERDICT}" "${tasks:-no compile or link}"
    [[ ${TRIAL_TESTS:-some} != none ]] || return 0
    [[ ${TRIAL_TESTS:-some} == all || $3 == a-clean || $3 == b-seeded ]] || return 0
    : > $tests
    local started=$(date +%s) bundles=0 broken=0 one=$tests.one
    if [[ $DEST == platform=macOS* ]]; then
        for bundle in $2/Build/Products/*/*.xctest(N); do
            bundles=$((bundles + 1))
            # A test that hangs must not hang the trial: give each bundle TRIAL_TIMEOUT seconds.
            ( cd $1 && perl -e 'alarm shift; exec @ARGV' ${TRIAL_TIMEOUT:-900} xcrun xctest $bundle > $one 2>&1 ) \
                || broken=$((broken + 1))
            # One line per bundle: the last "Executed" line is the bundle's total.
            grep -E 'Executed [0-9]+ tests?, with' $one | tail -1 >> $tests
            grep -E 'Test run with [0-9]+ tests?' $one | tail -1 >> $tests
            grep -E 'error:|failed' $one | head -20 >> $tests.failures
        done
    else
        ( cd $1 && xcodebuild test-without-building -scheme $SCHEME -destination $DEST -derivedDataPath $2 $SETTINGS > $one 2>&1 ) \
            || broken=1
        bundles=1
        grep -E 'Executed [0-9]+ tests?, with' $one | tail -1 >> $tests
        grep -E 'Test run with [0-9]+ tests?' $one | tail -1 >> $tests
    fi
    local xctest=$(grep 'Executed' $tests | sed -E 's/.*Executed ([0-9]+) tests?, with ([0-9]+) failures?.*/\1 \2/' \
        | awk '{ n += $1; f += $2 } END { if (NR) printf "%d XCTest (%d failed)", n, f }')
    local swift=$(grep 'Test run with' $tests | sed -E 's/.*Test run with ([0-9]+) tests?.*(passed|failed).*/\1 \2/' \
        | awk '{ n += $1; if ($2 == "failed") f++ } END { if (NR) printf "%d Swift Testing (%d runs failed)", n, f }')
    printf '%-9s tests %6ss %s bundles, %s not passing | %s %s\n' "" $(( $(date +%s) - started )) $bundles $broken "${xctest:-}" "${swift:-}"
}

if [[ ! -d $A ]]; then
    mkdir -p ${A:h} ${B:h}
    git clone -q --local --no-hardlinks $REPO $A || exit 1
    [[ -f $A/Package.swift ]] && find $A -maxdepth 1 \( -name '*.xcodeproj' -o -name '*.xcworkspace' \) -exec rm -rf {} +
fi
rm -rf $B $DDA $DDB $SHARED
cp -c -R $A $B

echo "== $ID ($SCHEME, $DEST)"
run_tests $A $DDA a-clean
run_tests $A $DDA a-again
$PORTER relocate --from-worktree $A --to-worktree $B --from-derived-data $DDA --to-derived-data $DDB > $DATA/$ID-relocate.log 2>&1
grep -E '^(signatures|swift driver|modules|plugins|leftovers|total|Error|  left alone)' $DATA/$ID-relocate.log | cut -c1-300
run_tests $B $DDB b-seeded
run_tests $B $DDB b-again
if [[ -n ${TRIAL_EDIT:-} ]]; then
    for side in a b; do
        [[ $side == a ]] && { checkout=$A; data=$DDA } || { checkout=$B; data=$DDB }
        echo "// trial edit" >> $checkout/$TRIAL_EDIT
        TRIAL_TESTS=none run_tests $checkout $data $side-edit
        git -C $checkout checkout -q -- $TRIAL_EDIT
    done
fi
