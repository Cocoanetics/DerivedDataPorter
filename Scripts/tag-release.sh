#!/usr/bin/env bash
# Check the committed release version before creating a local tag. Never pushes.
set -euo pipefail

if [ "$#" -ne 1 ] || ! [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Usage: Scripts/tag-release.sh <major.minor.patch>" >&2
  exit 1
fi

cd "$(git rev-parse --show-toplevel)"
revision=$(git rev-parse HEAD)
version=$(git show "$revision:Sources/DerivedDataPorter/PorterVersion.swift" |
  sed -n 's/^    public static let current = "\([^"]*\)"$/\1/p')

if [ "$version" != "$1" ]; then
  echo "Refusing tag $1: committed PorterVersion.current is '$version'." >&2
  echo "Update and commit PorterVersion.current before tagging." >&2
  exit 1
fi

git tag -a "$1" -m "Release $1" "$revision"
echo "Created local tag $1 at $revision; nothing has been pushed."
