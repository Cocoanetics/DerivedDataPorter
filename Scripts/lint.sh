#!/bin/zsh
# usage: lint.sh [--fix]
# Checks the Swift sources with two tools: how they are laid out against .swift-format, with
# the formatter that ships with the toolchain, and the rest against .swiftlint.yml, with
# SwiftLint (brew install swiftlint). --fix first lets both rewrite what they can.
# Exits non-zero when anything is reported, and when SwiftLint is not installed.
cd "$(dirname "$0")/.."
if ! command -v swiftlint > /dev/null; then
    echo "swiftlint not found: brew install swiftlint" >&2
    exit 1
fi
if [[ "$1" == "--fix" ]]; then
    # SwiftLint first: the formatter then lays out what it rewrote.
    swiftlint lint --fix --quiet
    swift format format --in-place --recursive --parallel Package.swift Sources Tests
fi
failed=0
swift format lint --strict --recursive --parallel Package.swift Sources Tests || failed=1
swiftlint lint --strict --quiet || failed=1
exit $failed
