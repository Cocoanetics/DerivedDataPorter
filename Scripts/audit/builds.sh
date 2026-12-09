#!/bin/zsh
# usage: builds.sh <id> <repository> swift <source file>
#        builds.sh <id> <repository> xcode <scheme> <source file>
#
# Builds in the folders audit.sh left, to see what a relocated folder costs where a folder that
# was built from nothing costs nothing. A copy of the relocated folder and a copy of the first
# native one are each placed at the path they were made for and built
#
#   as they are,
#   after a comment was appended to <source file>, a path inside the checkout,
#   and after a second comment.
#
# For each build: the time, the plan the build system used, and the tasks it ran. A comment
# changes no code, so the compiler has no reason to write an object file in the folder that
# compiled the file itself; see Docs/Modules.md for what a relocated folder does instead.
# TRIAL_REPEAT=<n> builds each folder n times as it is before the edits: Xcode can change
# between two plans from one run to the next, see Docs/How-It-Works.md. TRIAL_ACTION=build
# builds a scheme that has no tests, as for audit.sh.
#
# The source file is restored with its time. The copies are set aside as
# $TRIAL_DATA/<id>-b.built-relocated and <id>-b.built-native1, logs go to $TRIAL_DATA/<id>-audit.
set -u
ID=$1; REPO=$2; KIND=$3
ROOT=${TRIAL_ROOT:-/Volumes/SSD/Porter}
HERE=${0:A:h}
B=$ROOT/slots/${REPO:t}-agent-02
FIXED=(env -i HOME=$HOME PATH=$PATH TMPDIR=$TMPDIR)
if [[ $KIND == swift ]]; then
    DATA=${TRIAL_DATA:-/Volumes/SSD/SwiftPM/Porter}; SCHEME=; FILE=$B/$4; INSIDE=out
else
    DATA=${TRIAL_DATA:-/Volumes/SSD/Xcode/DerivedData/Porter}; SCHEME=$4; FILE=$B/$5; INSIDE=Build
fi
FB=$DATA/$ID-b; OUT=$DATA/$ID-audit
RECORDS=$FB/$INSIDE/Intermediates.noindex/XCBuildData
[[ -f $FILE ]] || { echo "no such file: $FILE"; exit 1 }
for folder in $FB $FB.built-relocated $FB.built-native1; do
    [[ -e $folder ]] && { echo "$folder exists"; exit 1 }
done
for which in relocated native1; do
    [[ -d $FB.$which ]] || { echo "$FB.$which is missing: run audit.sh first"; exit 1 }
done

build() {  # <label>
    local log=$OUT/$1.log ran=$OUT/$1.ran
    if [[ $KIND == swift ]]; then
        ( cd $B && /usr/bin/time -p $FIXED swift build --build-tests --scratch-path $FB > $log 2>&1 )
        grep -q '^Build complete' $log || { echo "$1 failed, see $log"; return 1 }
    else
        ( cd $B && /usr/bin/time -p $FIXED xcodebuild ${TRIAL_ACTION:-build-for-testing} -scheme $SCHEME \
            -destination platform=macOS -derivedDataPath $FB -skipPackagePluginValidation -skipMacroValidation > $log 2>&1 )
        grep -qE '^\*\* (TEST )?BUILD SUCCEEDED' $log || { echo "$1 failed, see $log"; return 1 }
    fi
    $HERE/ran.py $RECORDS/build.db > $ran
    # The kind of a command follows its target and configuration; gates and the like have none.
    local tasks=$(awk '/^X / { print $2; next }
        match($0, /:(Debug|Release):[A-Za-z]+/) { kind = substr($0, RSTART, RLENGTH); sub(/.*:/, "", kind); if (kind != "Gate") print kind }' $ran \
        | sort | uniq -c | sort -rn | awk '{printf "%s %s, ", $1, $2}')
    printf '%-28s %6s s  plan %s  %3d commands: %s\n' $1 "$(grep '^real' $log | tail -1 | awk '{print $2}')" \
        "$(tail -1 $RECORDS/prior-build-descriptions.txt 2> /dev/null | cut -c1-8)" "$(wc -l < $ran)" "${tasks:-no task of a target}"
}

mkdir -p $OUT
cp -p $FILE $OUT/source.keep
for which in relocated native1; do
    cp -cRp $FB.$which $FB
    for i in $(seq 1 ${TRIAL_REPEAT:-1}); do build $which-unchanged-$i; done
    echo "// audit $(date +%s)" >> $FILE
    build $which-first-edit
    echo "// audit $(date +%s)" >> $FILE
    build $which-second-edit
    cp -p $OUT/source.keep $FILE
    mv $FB $FB.built-$which
done
echo "files changed in the checkout afterwards: $(git -C $B status --porcelain | wc -l | tr -d ' ')"
