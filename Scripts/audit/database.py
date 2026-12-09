#!/usr/bin/env python3
"""Compares llbuild's records of a relocated build folder with those of two builds from nothing.

usage: database.py <relocated build.db> <native 1 build.db> <native 2 build.db> \
                   <live folder>=<relocated folder> [<live folder>=<native 1 folder>]

llbuild keeps a rule for every command, file and directory of a build: its name, a signature, a
value (for a file its size, time and checksum) and the rules it depended on. The three databases
are compared rule by rule. A difference counts only where the two native builds agree with each
other.

Erased before names are compared, because it is known to differ: the hash in the name of a
precompiled module and of its scan file, see Docs/Modules.md. The Swift driver's and the
scanner's own tasks have the whole task as their name, in MessagePack. They are compared as what
that decodes to, without the hashes and numbers that are new in every build. A job of the
driver is named by such a hash and nothing else, so of the jobs only the number can be compared.

The last arguments say where the relocated folder lies now, and the first native one, so that
what a rule records of a file can be compared with the file. A record is not the file's in a
folder that was built from nothing either: directories change after they were recorded, a
product is signed after it was linked, and a link is recorded as what it leads to.
"""
import collections
import json
import os
import re
import sqlite3
import struct
import sys

MODULE = re.compile(r'-[0-9A-Z]{20,26}(?=\.(?:pcm|scan)\b)')
HEX = re.compile(r'[0-9a-f]{32}')
NUMBER = re.compile(r'-?\d{15,20}')
UNPRINTABLE = re.compile(r'[\x00-\x1f\x7f�]')
KINDS = {'N': 'node', 'D': 'directory', 'S': 'directory signature', 'T': 'target'}


def text(raw):
    return UNPRINTABLE.sub('.', raw.decode('utf-8', 'replace'))


def unpack(data, at):
    """The MessagePack value at `at` and where the next one begins."""
    first = data[at]
    if first <= 0x7f: return first, at + 1
    if first <= 0x8f: return series(data, at + 1, 2 * (first & 15))
    if first <= 0x9f: return series(data, at + 1, first & 15)
    if first <= 0xbf: return text(data[at + 1:at + 1 + (first & 31)]), at + 1 + (first & 31)
    if first >= 0xe0: return first - 256, at + 1
    if first == 0xc0: return None, at + 1
    if first in (0xc2, 0xc3): return first == 0xc3, at + 1
    for codes, width, form in (((0xc4, 0xd9), 1, '>B'), ((0xc5, 0xda), 2, '>H'), ((0xc6, 0xdb), 4, '>I')):
        if first in codes:
            start = at + 1 + width
            length = struct.unpack_from(form, data, at + 1)[0]
            return text(data[start:start + length]), start + length
    numbers = {0xca: '>f', 0xcb: '>d', 0xcc: '>B', 0xcd: '>H', 0xce: '>I', 0xcf: '>Q', 0xd0: '>b', 0xd1: '>h', 0xd2: '>i', 0xd3: '>q'}
    if first in numbers:
        return struct.unpack_from(numbers[first], data, at + 1)[0], at + 1 + struct.calcsize(numbers[first])
    counts = {0xdc: (2, '>H', 1), 0xdd: (4, '>I', 1), 0xde: (2, '>H', 2), 0xdf: (4, '>I', 2)}
    if first in counts:
        width, form, factor = counts[first]
        return series(data, at + 1 + width, factor * struct.unpack_from(form, data, at + 1)[0])
    raise ValueError(first)


def series(data, at, count):
    values = []
    for _ in range(count):
        value, at = unpack(data, at)
        values.append(value)
    return values, at


def erased(value):
    if isinstance(value, str): return NUMBER.sub('<number>', MODULE.sub('-<module>', HEX.sub('<hash>', value)))
    if isinstance(value, list): return [erased(item) for item in value]
    return value


IDENTITIES = {}


def identity(raw):
    """The name of a rule without what is known to differ, and what kind of rule it is."""
    known = IDENTITIES.get(raw)
    if known: return known
    name = text(raw)
    kind = KINDS.get(name[:1], 'other')
    if name[:1] == 'X':
        try:
            length = struct.unpack_from('<I', raw, 1)[0]
            values, at = [], 5 + length
            while at < len(raw):
                value, at = unpack(raw, at)
                values.append(value)
            kind = 'task ' + str(values[0][0])
            name = 'X' + HEX.sub('<hash>', text(raw[5:5 + length])) + ' ' + json.dumps(erased(values))
        except (IndexError, TypeError, ValueError, struct.error):
            kind = 'task that cannot be read'
    elif name[:1] == 'C':
        match = re.search(r':(?:Debug|Release):([A-Za-z]+)', name)
        kind = 'command ' + (match.group(1) if match else 'of no target')
        if name[1:2] == '<': kind = 'gate'
    result = (MODULE.sub('-<module>', name) if name[:1] != 'X' else name, kind)
    IDENTITIES[raw] = result
    return result


def load(path):
    database = sqlite3.connect('file:' + path + '?mode=ro', uri=True)
    database.text_factory = bytes
    names = {key_id: bytes(key) for key_id, key in database.execute('select id, key from key_names')}
    rules = {}
    for key_id, value, signature, dependencies in database.execute('select key_id, value, signature, dependencies from rule_results'):
        # A dependency is the number of its rule, shifted to make room for two flags.
        listed = [(names.get(entry >> 2, b'?'), entry & 3) for (entry,) in struct.iter_unpack('<Q', bytes(dependencies or b''))]
        rules[names[key_id]] = (bytes(value), signature, listed)
    return rules


def files(value):
    """The size, time and checksum of each file in a value: kind, count, then 80 bytes a file."""
    if len(value) < 5: return None
    found = []
    for index in range(struct.unpack_from('<I', value, 1)[0]):
        at = 5 + index * 80
        if at + 80 > len(value): return None
        found.append(struct.unpack_from('<6Q', value, at) + (value[at + 48:at + 80],))
    return found


def table(counter, title):
    print(title + ':', sum(counter.values()), dict(counter.most_common(12)) if counter else '')


def against_files(rules, live, folder):
    """How many records of single files are not what the file is now."""
    state = collections.Counter()
    for raw, (value, _, _) in rules.items():
        name = text(raw)
        found = files(value)
        if name[:2] != 'N/' or name.endswith('/') or not found or len(found) != 1: continue
        try:
            info = os.lstat(name[1:].replace(live, folder, 1))
        except OSError:
            state['not there'] += 1
            continue
        state['there'] += 1
        if found[0][3] != info.st_size: state['of another size'] += 1
        if (found[0][4], found[0][5]) != divmod(info.st_mtime_ns, 10**9): state['of another time'] += 1
    return ', '.join('%d %s' % (state[key], key) for key in ('there', 'not there', 'of another size', 'of another time'))


def main():
    relocated, first, second = (load(path) for path in sys.argv[1:4])
    print('rules: relocated %d, native %d and %d' % (len(relocated), len(first), len(second)))
    r, a, b = (collections.defaultdict(list) for _ in range(3))
    for names, rules in ((r, relocated), (a, first), (b, second)):
        for raw in rules:
            names[identity(raw)[0]].append(raw)

    shared, only, lacking, unstable = (collections.Counter() for _ in range(4))
    examples = {}
    for name in set(r) | set(a) | set(b):
        counts = (len(r[name]), len(a[name]), len(b[name]))
        kind = identity((r[name] + a[name] + b[name])[0])[1]
        shared[kind] += min(counts)
        if counts[1] != counts[2]: unstable[kind] += max(counts[1:]) - min(counts[1:])
        elif counts[0] > counts[1]: only[kind] += counts[0] - counts[1]; examples.setdefault(('only relocated', kind), name)
        elif counts[0] < counts[1]: lacking[kind] += counts[1] - counts[0]; examples.setdefault(('only native', kind), name)
    table(shared, 'rules of the same name in all three')
    table(only, 'rules only in the relocated database')
    table(lacking, 'rules only in both native databases')
    table(unstable, 'rules in one native database only')
    for (side, kind), name in sorted(examples.items())[:12]:
        print('   %-14s %-28s %s' % (side, kind, name[:170]))

    signatures, natural, values, sizes, checksums, order, lists = (collections.Counter() for _ in range(7))
    shown = collections.Counter()

    def example(title, kind, line):
        if shown[(title.split(' (')[0], kind)] < 2:
            shown[(title.split(' (')[0], kind)] += 1
            print('   %s: %s' % (title, line))

    for name in set(r) & set(a) & set(b):
        if not len(r[name]) == len(a[name]) == len(b[name]) == 1: continue
        x, y, z = relocated[r[name][0]], first[a[name][0]], second[b[name][0]]
        kind = identity(r[name][0])[1]
        # Nothing tells one job of the driver from another across builds.
        if kind == 'task swift-driver-job-execution': continue
        if y[1] != z[1]: natural[kind] += 1
        elif x[1] != y[1]: signatures[kind] += 1; example('signature differs', kind, name[:190])
        if y[0][:1] == z[0][:1] != x[0][:1]: values[kind] += 1
        fx, fy, fz = files(x[0]), files(y[0]), files(z[0])
        if fx and fy and fz and len(fx) == len(fy) == len(fz):
            for p, q, s in zip(fx, fy, fz):
                if q[3] == s[3] != p[3]: sizes[kind] += 1; example('size differs (%d, native %d)' % (p[3], q[3]), kind, name[:170])
                if q[6] == s[6] != p[6]: checksums[kind] += 1
        ex, ey, ez = ([(identity(raw)[0], flags) for raw, flags in side[2]] for side in (x, y, z))
        if ey == ez and ex != ey:
            if sorted(ex) == sorted(ey): order[kind] += 1
            else:
                lists[kind] += 1
                extra = [d[:110] for d, _ in ex if (d, _) not in ey][:2]
                missing = [d[:110] for d, _ in ey if (d, _) not in ex][:2]
                example('dependencies differ', kind, '%s\n      only relocated %s\n      only native %s' % (name[:150], extra, missing))
    table(signatures, 'signatures that differ where the native builds agree')
    table(natural, 'signatures that differ between the native builds')
    table(values, 'kinds of value that differ')
    table(sizes, 'sizes on record that differ')
    table(checksums, 'checksums on record that differ')
    table(lists, 'lists of dependencies that differ')
    table(order, 'lists of dependencies in another order')
    for label, rules, argument in (('relocated', relocated, 4), ('native', first, 5)):
        if len(sys.argv) > argument:
            print('files on record in the %s folder: %s' % (label, against_files(rules, *sys.argv[argument].split('='))))


main()
