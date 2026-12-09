#!/bin/zsh
# usage: trial-combined.sh <id> <repository> <project and scheme name>
#
# The trial for a project that is built both ways into one scratch folder, as MissionControl is:
#
#     swift build --build-tests --scratch-path <scratch>
#     xcodegen generate && xcodebuild build … -derivedDataPath <scratch>/DerivedData
#
# Times both in checkout A from nothing and again, relocates the scratch folder, times both in
# checkout B, and finally times B from nothing: that last pair is "without ddporter".
# TRIAL_EDIT=<source file> appends a comment to that file in A and B before a further build.
#
# Checkouts are $TRIAL_ROOT/<id>/a/<name> and .../b/<name>, scratch folders
# $TRIAL_SCRATCH/<id>-sc-a and -b. The repository is cloned, never modified.
set -u
ID=$1; REPO=$2; NAME=$3
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}; DATA=${TRIAL_SCRATCH:-/Volumes/SSD/SwiftPM/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
A=$ROOT/$ID/a/${REPO:t}; B=$ROOT/$ID/b/${REPO:t}
# TRIAL_FOLDERS=slots: numbered slots in one flat folder, as MissionControl keeps its worktrees.
[[ ${TRIAL_FOLDERS:-same} == slots ]] && { A=$ROOT/slots/${REPO:t}-agent-01; B=$ROOT/slots/${REPO:t}-agent-02 }
SA=$DATA/$ID-sc-a; SB=$DATA/$ID-sc-b

seconds() { grep '^real' $1 | tail -1 | awk '{print $2}' }

build() {  # <checkout> <scratch folder> <label>
    local package=$DATA/$ID-sc-$3.swiftpm.log app=$DATA/$ID-sc-$3.xcode.log
    ( cd $1 && /usr/bin/time -p swift build --build-tests -v --scratch-path $2 > $package 2>&1 )
    local packageTasks=$(grep -E '^(Compile|Link) ' $package | awk '{print $1}' | sort | uniq -c | awk '{printf "%s %s, ", $1, $2}')
    printf '%-9s swift build %7ss  %-12s %s\n' $3 "$(seconds $package)" \
        "$(grep -qE '^Build complete' $package && echo ok || echo FAILED)" "${packageTasks:-no compile or link}"
    ( cd $1 && xcodegen generate > /dev/null 2>&1 && /usr/bin/time -p xcodebuild build -project $NAME.xcodeproj -scheme $NAME \
        -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath $2/DerivedData \
        -skipMacroValidation -skipPackagePluginValidation > $app 2>&1 )
    local appTasks=$(grep -E '^(SwiftCompile|CompileC|Ld|SwiftExplicitDependencyGeneratePcm|PrecompileModule) ' $app \
        | awk '{print $1}' | sort | uniq -c | awk '{printf "%s %s, ", $1, $2}')
    printf '%-9s xcodebuild  %7ss  %-12s %s\n' "" "$(seconds $app)" \
        "$(grep -qE '^\*\* BUILD SUCCEEDED' $app && echo ok || echo FAILED)" "${appTasks:-no compile or link}"
}

if [[ ! -d $A ]]; then
    mkdir -p ${A:h} ${B:h}
    git clone -q --local --no-hardlinks $REPO $A || exit 1
fi
mkdir -p $DATA
rm -rf $B $SA $SB
cp -c -R $A $B

echo "== $ID ($(git -C $A rev-parse --short HEAD))"
build $A $SA a-clean
build $A $SA a-again
/usr/bin/time -p $PORTER relocate --from-worktree $A --to-worktree $B --from-scratch-path $SA --to-scratch-path $SB \
    > $DATA/$ID-sc-relocate.log 2>&1
grep -E '^(patch|signatures|swift driver|modules|plugins|leftovers|total|Error|  left alone)' $DATA/$ID-sc-relocate.log | cut -c1-300
build $B $SB b-seeded
build $B $SB b-again
if [[ -n ${TRIAL_EDIT:-} ]]; then
    for side in a b; do
        [[ $side == a ]] && checkout=$A || checkout=$B
        echo "// trial edit" >> $checkout/$TRIAL_EDIT
        build $checkout $DATA/$ID-sc-$side $side-edit
        git -C $checkout checkout -q -- $TRIAL_EDIT
    done
fi
rm -rf $SB
build $B $SB b-clean
