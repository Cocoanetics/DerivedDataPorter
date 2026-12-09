#!/usr/bin/env python3
"""Shows which files of a folder something wrote.

usage: snapshot.py <folder>… > <snapshot>
       snapshot.py --diff <before> <after> [<depth>]

The first form lists every file below the folders with its modification time and size. The
second counts the files that were added, changed or removed between two such lists, by the
folder they are in, <depth> path components deep (8 if not given)."""
import collections
import os
import sys


def snapshot(folders):
    for root in folders:
        for folder, _, names in os.walk(root):
            for name in names:
                path = os.path.join(folder, name)
                try:
                    info = os.lstat(path)
                except OSError:
                    continue
                print(path, info.st_mtime_ns, info.st_size, sep='\t')


def load(path):
    table = {}
    with open(path, errors='replace') as handle:
        for line in handle:
            parts = line.rstrip('\n').split('\t')
            if len(parts) == 3:
                table[parts[0]] = (parts[1], parts[2])
    return table


def difference(before, after, depth):
    before, after = load(before), load(after)
    counts = collections.Counter()

    def area(path):
        return '/'.join(path.split('/')[:depth])

    for path, stamp in after.items():
        if path not in before:
            counts[(area(path), 'added')] += 1
        elif before[path] != stamp:
            counts[(area(path), 'changed')] += 1
    for path in before:
        if path not in after:
            counts[(area(path), 'removed')] += 1
    print('files before %d, after %d' % (len(before), len(after)))
    for (where, what), count in sorted(counts.items()):
        print('%7d %-8s %s' % (count, what, where))


if __name__ == '__main__':
    if len(sys.argv) >= 4 and sys.argv[1] == '--diff':
        difference(sys.argv[2], sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 8)
    elif len(sys.argv) >= 2 and sys.argv[1] != '--diff':
        snapshot(sys.argv[1:])
    else:
        sys.exit(__doc__)
