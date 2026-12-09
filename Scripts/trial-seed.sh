#!/bin/zsh
# usage: trial-seed.sh [<id>]
#
# Seeding a worktree whose sources are ahead of the seed's. Runs on the checkouts and scratch
# folders that `TRIAL_FOLDERS=slots trial-combined.sh <id> … MissionControl` leaves behind:
#
#   1. B gets a changed function body and a new file, then A's scratch folder.
#   2. B is built once, the way a slot is warmed: swift build --build-tests, xcodegen, xcodebuild.
#   3. B is built again as its first user would, and from an environment SwiftPM has not seen.
#   4. A is brought to the same state and built, for comparison.
#
# Both checkouts are put back at the end. The edit is MissionControl's own: a statement added in
# Sources/DecisionKit/Decision.swift, a module that most others import.
set -u
ID=${1:-mcs}; NAME=MissionControl
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}; DATA=${TRIAL_SCRATCH:-/Volumes/SSD/SwiftPM/Porter}
PORTER=${DDPORTER:-/Volumes/SSD/SwiftPM/DerivedDataPorter/release/ddporter}
A=$ROOT/slots/$NAME-agent-01; B=$ROOT/slots/$NAME-agent-02
SA=$DATA/$ID-sc-a; SB=$DATA/$ID-sc-b
EDITED=Sources/DecisionKit/Decision.swift; ADDED=Sources/DecisionKit/SeedTrialProbe.swift
SESSION=$(date +%s)

seconds() { grep '^real' $1 | tail -1 | awk '{print $2}' }

build() {  # <checkout> <scratch folder> <label> [swift|both] [VAR=value, for an environment not seen]
    local package=$DATA/$ID-seed-$3.swiftpm.log app=$DATA/$ID-seed-$3.xcode.log
    if [[ -n ${5:-} ]]; then
        ( cd $1 && /usr/bin/time -p env $5 swift build --build-tests -v --scratch-path $2 > $package 2>&1 )
    else
        ( cd $1 && /usr/bin/time -p swift build --build-tests -v --scratch-path $2 > $package 2>&1 )
    fi
    local tasks=$(grep -E '^(Compile|Link|Emitting module|Generate|Copy|Compiling Clang module) ' $package \
        | awk '{print $1}' | sort | uniq -c | awk '{printf "%s %s, ", $1, $2}')
    printf '%-12s swift build %7ss  %-6s %s\n' $3 "$(seconds $package)" \
        "$(grep -qE '^Build complete' $package && echo ok || echo FAILED)" "${tasks:-nothing to do}"
    echo "             Swift files: $(grep -cE '^Compile [^ ]+\.swift' $package)" \
        "  manifest compiles: $(grep -c 'pm/ManifestAPI' $package)" \
        "  plugin compiles: $(grep -cE 'dsymutil .*plugins/cache' $package)" \
        "  plans made: $(grep -c 'Constructing description' $package)"
    [[ ${4:-both} == swift ]] && return
    ( cd $1 && xcodegen generate > /dev/null 2>&1 && /usr/bin/time -p xcodebuild build -project $NAME.xcodeproj -scheme $NAME \
        -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath $2/DerivedData \
        -skipMacroValidation -skipPackagePluginValidation > $app 2>&1 )
    local appTasks=$(grep -E '^(SwiftCompile|CompileC|Ld|SwiftExplicitDependencyGeneratePcm|PrecompileModule|SwiftEmitModule) ' $app \
        | awk '{print $1}' | sort | uniq -c | awk '{printf "%s %s, ", $1, $2}')
    printf '%-12s xcodebuild  %7ss  %-6s %s\n' "" "$(seconds $app)" \
        "$(grep -qE '^\*\* BUILD SUCCEEDED' $app && echo ok || echo FAILED)" "${appTasks:-nothing to do}"
    # Which targets compiled Swift files: a package that Xcode describes differently in B shows here.
    local targets=$(grep -E '^SwiftCompile ' $app | grep -oE "\(in target '[^']+'" | sed -E "s/\(in target '//; s/'//" \
        | sort | uniq -c | awk '{printf "%s:%s ", $2, $1}')
    [[ -n $targets ]] && echo "             Swift files by target: $targets"
}

newer() {  # <checkout>: what later commits could bring
    /usr/bin/sed -i '' 's|^        self.label = label$|        self.label = label; _ = label.count|' $1/$EDITED
    print -r -- 'func seedTrialProbe() -> Int { 42 }' > $1/$ADDED
    echo "             $(git -C $1 status --porcelain | tr '\n' ' ')"
}

[[ -d $A && -d $B && -d $SA ]] || { echo "run trial-combined.sh with TRIAL_FOLDERS=slots first"; exit 1 }

echo "## A, the seed, brought up to date"
build $A $SA a-sync
build $A $SA a-again

echo "## B gets a newer state, then A's build folder"
newer $B
sync
[[ $SB == $DATA/$ID-sc-b ]] && rm -rf $SB
/usr/bin/time -p $PORTER relocate --from-worktree $A --to-worktree $B --from-scratch-path $SA --to-scratch-path $SB \
    > $DATA/$ID-seed-relocate.log 2>&1
grep -E '^(patch|signatures|swift driver|modules|plugins|source times|leftovers|total|Error|real|  note)' \
    $DATA/$ID-seed-relocate.log | cut -c1-420

echo "## B, the build that belongs to seeding"
build $B $SB b-warm
echo "## B, the first build of whoever works there"
build $B $SB b-first
echo "## B, the same from a shell environment SwiftPM has not seen"
build $B $SB b-first-env swift DDP_TRIAL_SESSION=$SESSION

echo "## A brought to the same state, for comparison"
newer $A
build $A $SA a-newer
build $A $SA a-next
build $A $SA a-next-env swift DDP_TRIAL_SESSION=$SESSION

echo "## both back to the commit"
git -C $A checkout -q -- $EDITED; git -C $B checkout -q -- $EDITED
rm -f $A/$ADDED $B/$ADDED
build $A $SA a-resync
echo "             A: $(git -C $A status --porcelain | wc -l | tr -d ' ') changed, B: $(git -C $B status --porcelain | wc -l | tr -d ' ') changed"
