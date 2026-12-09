#!/bin/zsh
# usage: xcode-build.sh <worktree a|b> <logname> [lines]
# Extra build settings: XCB_EXTRA='SDK_STAT_CACHE_DIR=/shared/dir' xcode-build.sh a log
R=${0:A:h:h}; P=/Volumes/SSD/Xcode/DerivedData/Porter
cd $R/.worktrees/wt-$1/Sample
/usr/bin/time -p xcodebuild -project Sample.xcodeproj -scheme Sample -destination 'generic/platform=iOS Simulator' -derivedDataPath $P/dd-$1 build ${=XCB_EXTRA} > $P/$2.log 2>&1
grep -E '^(real|\*\*)' $P/$2.log
grep -E '^[A-Z][A-Za-z]+ ' $P/$2.log | awk '{print $1}' | sort | uniq -c | sort -rn | head -${3:-30}
