#!/bin/zsh
# usage: trial-coverage.sh <id> <repository>
#
# Whether a coverage report made from a relocated folder is the one of the original.
#
# The tests of a package run with code coverage in checkout A, the scratch folder is relocated
# for checkout B, and three reports are compared, each with its totals and the places its source
# files are named at:
#
#   A          the test binary of A with the profile of its run
#   B, moved   the relocated test binary with that profile, which a relocation leaves as it is
#   B, run     what `swift test --enable-code-coverage` reports after it ran in the relocated folder
#
# A profile finds a function by its name, and the name of a function that is private to its file
# begins with the file's path. The relocation keeps those names, so the second report has the
# counts of the first. The third lists how many function names still carry an old path.
# audit/coverage.py then walks the coverage data of every file in the relocated folder.
#
# TRIAL_NATIVE=1 also builds B from nothing at the path the relocated folder was made for and
# compares the coverage data of the two, file by file.
#
# Checkouts are the slots $TRIAL_ROOT/slots/<name>-agent-01 and -02, cloned from the repository,
# which is never modified. Scratch folders are $TRIAL_SCRATCH/<id>-a and <id>-b; logs and reports
# go to $TRIAL_SCRATCH/<id>-audit. With TRIAL_NATIVE=1 the relocated folder is kept as it was
# before the tests ran in <id>-b.relocated, the one the tests ran in ends as <id>-b.tested, and
# the native build as <id>-b.native. Nothing is removed at the end.
set -u
ID=$1; REPO=$2
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}; DATA=${TRIAL_SCRATCH:-/Volumes/SSD/SwiftPM/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
HERE=${0:A:h}
A=$ROOT/slots/${REPO:t}-agent-01; B=$ROOT/slots/${REPO:t}-agent-02
FA=$DATA/$ID-a; FB=$DATA/$ID-b; OUT=$DATA/$ID-audit
FIXED=(env -i HOME=$HOME PATH=$PATH TMPDIR=$TMPDIR)
PLACES=("checkout A=$A" "checkout B=$B" "build folder A=$FA" "build folder B=$FB")

for folder in $FA $FB $FB.relocated $FB.tested $FB.native; do
    [[ -e $folder ]] && { echo "$folder exists"; exit 1 }
done
mkdir -p ${A:h} $OUT
[[ -d $A ]] || git clone -q --local --no-hardlinks $REPO $A || exit 1
[[ -d $B ]] || git clone -q --local --no-hardlinks $REPO $B || exit 1

tests() {  # <checkout> <scratch folder> <label>
    local log=$OUT/$3.log
    ( cd $1 && /usr/bin/time -p $FIXED swift test --enable-code-coverage --scratch-path $2 > $log 2>&1 )
    echo "$3: $(grep -a '^real' $log | tail -1 | awk '{print $2}') s, $(grep -a -E 'Test run with|Executed [0-9]+ tests' $log | tail -1 | cut -c1-90)"
}

report() {  # <label> <scratch folder>, for the profile and the test binary in it
    xcrun llvm-cov export -summary-only -instr-profile ${PROFILE/$FA/$2} ${BINARY/$FA/$2} > $OUT/$1.json 2> $OUT/$1.err
    [[ -s $OUT/$1.err ]] && echo "llvm-cov says: $(head -c 300 $OUT/$1.err)"
    $HERE/audit/coverage-report.py $OUT/$1.json $PLACES
}

echo "## A"
tests $A $FA a
PROFILE=$(print -l $FA/**/codecov/default.profdata(N) | head -1)
BUNDLE=$(print -l ${PROFILE:h:h}/*.xctest(N/) | head -1)
BINARY=$BUNDLE/Contents/MacOS/${BUNDLE:t:r}
[[ -f $PROFILE && -f $BINARY ]] || { echo "no profile or no test binary in $FA"; exit 1 }
report a $FA

echo "## relocation"
sync
$FIXED $PORTER relocate --from-worktree $A --to-worktree $B --from-scratch-path $FA --to-scratch-path $FB > $OUT/relocate.log 2>&1
grep -E '^(patch|coverage|leftovers|total|Error|  note)' $OUT/relocate.log | cut -c1-300
[[ -d $FB ]] || exit 1
cmp -s $PROFILE ${PROFILE/$FA/$FB} && echo "the profile is the one of A, byte for byte"
[[ -n ${TRIAL_NATIVE:-} ]] && cp -c -R $FB $FB.relocated

echo "## B, the relocated binary with the profile from A"
report b-moved $FB

echo "## B, after its own test run"
tests $B $FB b
report b-run $FB
JSON=$(print -l ${${PROFILE/$FA/$FB}:h}/*.json(N) | head -1)
[[ -n $JSON ]] && { echo "swift test's own report:"; $HERE/audit/coverage-report.py $JSON $PLACES }

echo "## coverage data in the relocated folder"
$HERE/audit/coverage.py $FB

if [[ -n ${TRIAL_NATIVE:-} ]]; then
    echo "## against a build from nothing"
    mv $FB $FB.tested
    ( cd $B && /usr/bin/time -p $FIXED swift build --build-tests --enable-code-coverage --scratch-path $FB > $OUT/native.log 2>&1 )
    grep -q '^Build complete' $OUT/native.log || { echo "the native build failed, see $OUT/native.log"; exit 1 }
    echo "native: $(grep '^real' $OUT/native.log | tail -1 | awk '{print $2}') s"
    mv $FB $FB.native
    # A build names the checkout folder in lowercase as well, for what a build tool plugin writes.
    $HERE/audit/coverage.py $FB.relocated $FB.native $A=$B $FA=$FB ${(L)A:t}=${(L)B:t}
fi
