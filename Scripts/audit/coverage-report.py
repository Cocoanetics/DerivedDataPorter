#!/usr/bin/env python3
"""Says where a coverage report finds its source files.

usage: coverage-report.py <export.json> <label>=<path>…

<export.json> is what `llvm-cov export` prints, or the file that `swift test
--enable-code-coverage` leaves beside the profile. Prints the totals and counts the files by the
place they are named at: the first <path> that a file's name begins with.

A report that was not made with -summary-only lists the functions as well. The name of a
function that is private to its file begins with the file's path, and the report takes the path
away where it is the path of the function's file. Names that still begin with a <path> are
counted: after a move those are the private functions of files that were not compiled since."""
import collections
import json
import sys


def place(name, places):
    return next((label for label, path in places if name.startswith(path + '/')), None)


def main():
    with open(sys.argv[1]) as handle:
        data = json.load(handle)['data'][0]
    places = [argument.split('=', 1) for argument in sys.argv[2:]]
    totals = data['totals']
    print(', '.join('%s %d, covered %d' % (key, totals[key]['count'], totals[key]['covered'])
                    for key in ('lines', 'functions', 'regions')))

    files = collections.Counter()
    lines = collections.Counter()
    covered = collections.Counter()
    for entry in data['files']:
        where = place(entry['filename'], places) or 'elsewhere'
        files[where] += 1
        lines[where] += entry['summary']['lines']['count']
        covered[where] += entry['summary']['lines']['covered']
    print('files %d' % len(data['files']))
    for where, count in files.most_common():
        print('   %-22s %5d files, %7d lines, %6d covered' % (where, count, lines[where], covered[where]))

    functions = data.get('functions')
    if functions:
        names = collections.Counter(place(entry['name'], places) for entry in functions)
        print('function names %d, with a path in front %d' % (len(functions), len(functions) - names[None]))
        for where, count in names.most_common():
            if where is not None:
                print('   %-22s %5d' % (where, count))


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    main()
