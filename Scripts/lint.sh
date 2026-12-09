#!/bin/zsh
# usage: lint.sh [--fix]
# Checks the Swift sources against .swift-format with the formatter that ships with the
# toolchain. --fix rewrites the files instead. Exits non-zero when anything is reported.
cd "$(dirname "$0")/.."
if [[ "$1" == "--fix" ]]; then
    swift format format --in-place --recursive --parallel Package.swift Sources Tests
fi
swift format lint --strict --recursive --parallel Package.swift Sources Tests
