#!/usr/bin/env python3
"""Says whether Xcode's index database was made from the index store beside it.

usage: xcode-index.py <Index.noindex> <checkout> [<other checkout>…]

Xcode.app keeps an index store in Index.noindex/DataStore and derives a database from it in
Index.noindex/UniDB, which it makes anew when there is none. A unit file can have several
names, see Docs/Index.md. Prints how many unit files the store holds, how many of them the
database names, and how often the database mentions each checkout: after Xcode has opened a
relocated folder it should name every unit file, the new checkout often and the original
never."""
import glob
import mmap
import os
import re
import sys


def main():
    root, checkouts = sys.argv[1].rstrip('/'), sys.argv[2:]
    units = glob.glob(root + '/DataStore/v*/units')
    if not units:
        sys.exit('no index store in ' + root)
    files = {}
    for name in os.listdir(units[0]):
        try:
            files.setdefault(os.stat(os.path.join(units[0], name)).st_ino, []).append(name)
        except OSError:
            continue
    print('unit files %d, under %d names' % (len(files), sum(len(names) for names in files.values())))
    databases = glob.glob(root + '/UniDB/*/v*/*/data.mdb')
    if not databases:
        print('no database: Xcode has not opened this folder yet')
        return
    for path in databases:
        with open(path, 'rb') as handle:
            data = mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ)
            named = sum(1 for names in files.values() if any(data.find(name.encode()) >= 0 for name in names))
            print('database %s: names %d of the %d unit files' % (path[len(root) + 1:], named, len(files)))
            for checkout in checkouts:
                mentions = len(re.findall(re.escape(checkout.rstrip('/').encode()) + b'/', data))
                print('   mentions of %s: %d' % (checkout, mentions))


if __name__ == '__main__':
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    main()
