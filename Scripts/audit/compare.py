#!/usr/bin/env python3
"""Compares a relocated build folder with two builds made from nothing at the same place.

usage: compare.py <relocated> <native 1> <native 2> <report.tsv> [<old name>=<new name>…]

Two builds from nothing differ from each other: times, identifiers, the order of entries. A
difference between the relocated folder and a native one therefore counts only where the two
native builds agree with each other, or where the relocated file has content of a kind that
neither native build has. Content is compared as a set of pieces: the leaves of a JSON file, the
lines of a text file, the printable strings of anything else. "Of a kind" means equal after
numbers, hashes and identifiers are replaced by placeholders.

Standard output gets one line per kind of file with these counts:

  equal      the same bytes in all three folders
  varies     the two native builds differ, and the relocated file shows nothing beyond that
  bytes      the bytes differ but no piece does: order, binary data
  modules    equal once the names of precompiled modules and of their index units are erased
  old name   equal once, on top of that, each <old name> is replaced by its <new name>
  other      none of these explains it
  extra      only in the relocated folder
  missing    in both native folders, not in the relocated one
  renamed    extra, and missing under a name that differs only in a hash: counted under the
  as         relocated folder's name ("renamed") and under the native one ("as")
  unstable   in one native folder only: the name itself varies from build to build

The report has one line per file that is not `equal`: verdict, path, size, and for `other` up to
three pieces of each side. It quotes file contents. A build folder holds the environment of the
processes that built it, so compare folders that were built with an emptied environment, as
audit.sh does, or keep the report to yourself.
"""
import collections
import concurrent.futures
import hashlib
import json
import os
import re
import sys

UUID = re.compile(rb'[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}')
HEX = re.compile(rb'[0-9a-fA-F]{12,}')
BASE36 = re.compile(rb'(?<![0-9A-Za-z])(?=[A-Z]*[0-9])[0-9A-Z]{11,26}(?![0-9A-Za-z])')
STOP = ('checkouts', 'repositories', 'artifacts', 'plugins', 'prebuilts', 'units', 'records', 'Products', 'Logs', 'SourcePackages')
NUMBER = re.compile(rb'\d+')
STRINGS = re.compile(rb'[\x20-\x7e]{6,}')
SECRET = re.compile(rb'TOKEN|SECRET|PASSWORD|API_KEY|PRIVATE', re.I)


def walk(root):
    """Relative path of every file and symbolic link under root; a link maps to its target."""
    found = {}
    stack = [root]
    while stack:
        directory = stack.pop()
        with os.scandir(directory) as entries:
            for entry in entries:
                relative = os.path.relpath(entry.path, root)
                if entry.is_symlink():
                    found[relative] = 'link:' + os.readlink(entry.path)
                elif entry.is_dir(follow_symlinks=False):
                    stack.append(entry.path)
                else:
                    found[relative] = None
    return found


def digest(path):
    hasher = hashlib.blake2b(digest_size=16)
    with open(path, 'rb') as file:
        while True:
            chunk = file.read(1 << 20)
            if not chunk:
                break
            hasher.update(chunk)
    return hasher.hexdigest()


def masked(text):
    """A path or a piece of content with everything that looks like a hash or a number replaced."""
    text = UUID.sub(b'<uuid>', text)
    text = HEX.sub(b'<hex>', text)
    text = BASE36.sub(b'<hash>', text)
    return NUMBER.sub(b'0', text)


MODULE = re.compile(rb'-[0-9A-Z]{20,26}\.pcm')
MODULE_UNIT = re.compile(rb'\.pcm-[0-9A-Z]{10,14}')
CAUSES = []


def causes(old_names):
    """The known causes of a difference, in the order they are tried: a label and what it erases."""
    def modules(piece):
        return MODULE_UNIT.sub(b'.pcm-<unit>', MODULE.sub(b'-<module>.pcm', piece))
    CAUSES.append(('modules', modules))
    if old_names:
        pattern = re.compile(b'|'.join(re.escape(old.encode()) for old, _ in old_names))
        table = {old.encode(): new.encode() for old, new in old_names}
        CAUSES.append(('old name', lambda piece: pattern.sub(lambda match: table[match.group()], modules(piece))))


def leaves(value, prefix, out):
    if isinstance(value, dict):
        for key, item in value.items():
            leaves(item, prefix + '.' + str(key), out)
    elif isinstance(value, list):
        for item in value:
            leaves(item, prefix + '[]', out)
    else:
        out.add((prefix + ' = ' + json.dumps(value)).encode())


def pieces(path):
    """The content of a file as a set of comparable pieces."""
    with open(path, 'rb') as file:
        data = file.read()
    if b'\0' not in data[:65536]:
        if path.endswith(('.json', '.resolved', '.xcbuilddata/manifest.json')) or data[:1] in (b'{', b'['):
            try:
                out = set()
                leaves(json.loads(data), '', out)
                return out
            except ValueError:
                pass
        try:
            data.decode('utf-8')
            return set(data.split(b'\n'))
        except UnicodeDecodeError:
            pass
    return set(STRINGS.findall(data))


def kind(relative):
    """A label for the report: where the file lies and what it is, without hashes."""
    parts = masked(relative.encode()).decode().split('/')
    name = parts.pop()
    extension = name[name.rfind('.'):] if '.' in name[1:] else name
    area = []
    for part in parts:
        if part.endswith('.build'):
            area.append('*.build')
            break
        area.append(part)
        if part in STOP or part.startswith('<hash>') or len(area) == 3:
            break
    return '/'.join(area) + ' … ' + extension


def show(piece):
    # Values of environment variables are never quoted.
    if SECRET.search(piece) or b'environment' in piece.lower() or b'.env' in piece.lower():
        return '[not shown]'
    return piece[:220].decode('utf-8', 'replace').replace('\t', ' ').replace('\n', ' ')


def compare(relative, roots):
    """The verdict for a file that all three folders have, with up to three pieces as evidence."""
    paths = [os.path.join(root, relative) for root in roots]
    sizes = [os.path.getsize(path) for path in paths]
    hashes = [digest(path) for path in paths]
    if hashes[0] == hashes[1] == hashes[2]:
        return 'equal', sizes[0], ''
    relocated, first, second = (pieces(path) for path in paths)
    stable = hashes[1] == hashes[2]
    label = 'bytes'
    for cause, erase in [('', lambda piece: piece)] + CAUSES:
        r, a, b = ({erase(piece) for piece in side} for side in (relocated, first, second))
        extra = r - a - b
        lacking = (a & b) - r
        if not stable:
            natural = {masked(piece) for piece in (a ^ b)}
            extra = {piece for piece in extra if masked(piece) not in natural}
            lacking = {piece for piece in lacking if masked(piece) not in natural}
        if not extra and not lacking:
            if stable:
                return 'differs', sizes[0], cause or label
            return ('varies', sizes[0], '') if not cause else ('beyond', sizes[0], cause)
    evidence = [b'+ ' + piece for piece in sorted(extra)[:3]] + [b'- ' + piece for piece in sorted(lacking)[:3]]
    text = 'other: %d pieces: ' % (len(extra) + len(lacking)) + ' | '.join(show(piece) for piece in evidence)
    return ('differs' if stable else 'beyond'), sizes[0], text


def main():
    roots = [os.path.abspath(argument) for argument in sys.argv[1:4]]
    causes([tuple(argument.split('=', 1)) for argument in sys.argv[5:]])
    trees = [walk(root) for root in roots]
    everything = set().union(*trees)
    rows = []
    shared = []
    for relative in sorted(everything):
        present = [relative in tree for tree in trees]
        if all(present):
            targets = [tree[relative] for tree in trees]
            if any(target is not None for target in targets):
                verdict = 'equal' if targets[0] == targets[1] == targets[2] else ('differs' if targets[1] == targets[2] else 'varies')
                rows.append((relative, verdict, 0, ' / '.join(str(target) for target in targets) if verdict != 'equal' else ''))
            else:
                shared.append(relative)
        elif present[1] != present[2]:
            rows.append((relative, 'unstable', 0, 'in ' + ', '.join(n for n, p in zip(('relocated', 'native 1', 'native 2'), present) if p)))
        elif present[0]:
            rows.append((relative, 'extra', os.path.getsize(os.path.join(roots[0], relative)) if trees[0][relative] is None else 0, ''))
        else:
            rows.append((relative, 'missing', os.path.getsize(os.path.join(roots[1], relative)) if trees[1][relative] is None else 0, ''))
    with concurrent.futures.ThreadPoolExecutor(max_workers=10) as pool:
        for relative, result in zip(shared, pool.map(lambda r: compare(r, roots), shared, chunksize=64)):
            rows.append((relative, result[0], result[1], result[2]))

    # A file that is extra under one name and missing under another: the same file, named by another hash.
    stems = collections.defaultdict(lambda: [0, 0])
    for relative, verdict, _, _ in rows:
        if verdict in ('extra', 'missing'):
            stems[masked(relative.encode())][verdict == 'missing'] += 1
    renamed = {stem for stem, (extra, missing) in stems.items() if extra and missing}

    table = collections.defaultdict(collections.Counter)
    with open(sys.argv[4], 'w') as report:
        for relative, verdict, size, evidence in sorted(rows):
            column = verdict
            if verdict in ('extra', 'missing') and masked(relative.encode()) in renamed:
                evidence = 'under another name in the ' + ('native folders' if verdict == 'extra' else 'relocated folder')
                column = 'renamed' if verdict == 'extra' else 'as'
            elif verdict in ('differs', 'beyond'):
                column = evidence.split(':')[0] if evidence.startswith('other') or verdict == 'differs' else 'other'
                if verdict == 'beyond' and not evidence.startswith('other'):
                    column = evidence
            table[kind(relative)][column] += 1
            if verdict != 'equal':
                report.write('\t'.join((verdict, relative, str(size), evidence)) + '\n')
    columns = ['equal', 'varies', 'bytes'] + [cause for cause, _ in CAUSES] + ['other', 'extra', 'missing', 'renamed', 'as', 'unstable']
    print('files: relocated %d, native %d and %d' % tuple(len(tree) for tree in trees))
    print(''.join('%-9s' % column for column in columns) + 'kind')
    totals = collections.Counter()
    for label in sorted(table):
        counts = table[label]
        totals.update(counts)
        print(''.join('%-9s' % (counts[column] or '.') for column in columns) + label)
    print(''.join('%-9s' % totals[column] for column in columns) + 'all')


main()
