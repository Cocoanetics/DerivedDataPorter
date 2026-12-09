#!/bin/zsh
# usage: trial-build.sh <source dir> <derived data dir> <log file> [lines]
# Builds the project the way TRIAL_ARGS says, e.g.
#   TRIAL_ARGS='-project App.xcodeproj -scheme App -configuration Debug SDK_STAT_CACHE_DIR=/shared'
cd $1
/usr/bin/time -p xcodebuild ${=TRIAL_ARGS} -derivedDataPath $2 build > $3 2>&1
grep -E '^(real|\*\*)' $3
grep -E '^[A-Z][A-Za-z]+ ' $3 | awk '{print $1}' | sort | uniq -c | sort -rn | head -${4:-12}
