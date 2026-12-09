#!/usr/bin/env python3
"""Waits until Xcode has finished what it does on its own, and says what that cost.

usage: xcode-watch.py <log> <seconds> <quiet seconds> <folder>…

Xcode.app says nowhere when it is done with indexing. This samples every two seconds how much
of the processors Xcode and the processes that build and index for it use, and every ten
seconds how many unit files the index stores below the folders hold. It ends after <seconds>, or
when the processes have used less than a fifth of one core for <quiet seconds> and no unit was
written in that time. One sample of less than a whole core among quiet ones does not end the
quiet: an idle Xcode does something about once a minute.

Every sample goes to <log>. The last line has the time until it became quiet, the processor
time used in core-seconds and the number of units. Other builds on the machine count too, so
nothing else should build while this runs."""
import os
import subprocess
import sys
import time

NAMES = ('Xcode', 'SourceKitService', 'com.apple.dt.SKAgent', 'XCBBuildService', 'SWBBuildService',
         'swift-frontend', 'clang', 'swift-plugin-server', 'swift-driver', 'swiftc', 'ld', 'libtool', 'dsymutil')


def load():
    """Percent of one core per process name."""
    listing = subprocess.run(['ps', '-Axo', 'pcpu=,comm='], capture_output=True, text=True).stdout
    total = {}
    for line in listing.splitlines():
        value, _, command = line.strip().partition(' ')
        name = command.strip().rsplit('/', 1)[-1]
        if name in NAMES:
            total[name] = total.get(name, 0.0) + float(value.replace(',', '.'))
    return total


def units(folders):
    """How many unit files there are, and when the newest was written."""
    count, newest = 0, 0
    for folder in folders:
        for where, _, names in os.walk(folder):
            if os.path.basename(where) == 'units':
                count += len(names)
                newest = max(newest, os.stat(where).st_mtime)
    return count, newest


def calm(since, now, total, was_busy, changed):
    """Since when the processes have been quiet, after one more sample of their load."""
    if changed or total >= 100 or (total >= 20 and was_busy):
        return None
    if since is None and total < 20:
        return now
    return since


def main():
    log, limit, quiet = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
    folders = sys.argv[4:]
    start = time.time()
    used = 0.0
    calm_since = None
    was_busy = False
    last_units = units(folders)
    next_units = start + 10
    with open(log, 'w') as out:
        while True:
            time.sleep(2)
            now = time.time()
            sample = load()
            total = sum(sample.values())
            used += total / 100 * 2
            changed = False
            if now >= next_units:
                current = units(folders)
                changed = current != last_units
                last_units = current
                next_units = now + 10
            busy = total >= 20 or changed
            calm_since = calm(calm_since, now, total, was_busy, changed)
            was_busy = busy
            top = ' '.join('%s=%.0f' % (name, value)
                           for name, value in sorted(sample.items(), key=lambda item: -item[1]) if value >= 1)
            print('%7.1f s  load %6.0f%%  core-seconds %8.1f  units %d  %s' % (now - start, total, used, last_units[0], top),
                  file=out, flush=True)
            if now - start >= limit or (calm_since is not None and not busy and now - calm_since >= quiet):
                settled = 'never' if calm_since is None else '%.1f s' % (calm_since - start)
                print('end after %.1f s, quiet since %s, core-seconds %.1f, units %d' % (now - start, settled, used, last_units[0]),
                      file=out, flush=True)
                break


if __name__ == '__main__':
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    main()
