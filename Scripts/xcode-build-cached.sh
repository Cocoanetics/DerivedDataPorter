#!/bin/zsh
# usage: cbuild.sh <worktree a|b> <dd-name> <logname>   (compilation caching with a shared CAS)
R=${0:A:h:h}; P=/Volumes/SSD/Xcode/DerivedData/Porter
cd $R/.worktrees/wt-$1/Sample
/usr/bin/time -p xcodebuild -project Sample.xcodeproj -scheme Sample -destination 'generic/platform=iOS Simulator' -derivedDataPath $P/$2 build COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH=$P/shared-cas2 COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES SWIFT_ENABLE_PREFIX_MAPPING=YES "OTHER_SWIFT_FLAGS=\$(inherited) -scanner-prefix-map $R/.worktrees/wt-$1=/^src -scanner-prefix-map $P/$2=/^dd" CLANG_ENABLE_PREFIX_MAPPING=YES > $P/$3.log 2>&1
grep -E '^(real|\*\*)' $P/$3.log
echo "cache hit: $(grep -c 'cache hit' $P/$3.log)  cache miss: $(grep -c 'cache miss' $P/$3.log)"
grep -E '^[A-Z][A-Za-z]+ ' $P/$3.log | awk '{print $1}' | sort | uniq -c | sort -rn | head -${4:-8}
