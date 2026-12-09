#!/usr/bin/env python3
"""Reads the coverage data of the Mach-O files in a build folder.

usage: coverage.py <folder>
       coverage.py <relocated> <native> <old>=<new>…

With one folder: walks the lists of source files and the function records of every thin Mach-O
file the way a relocation does. Counts how the lists are written, names every file whose data
cannot be walked, and checks that each function record names a list its file has: a record
refers to its list by a hash of the list's bytes.

With two folders that were made for the same path, one relocated and one built there: says of
the four sections of coverage data whether every difference between a file and its twin is one
that a relocation is known to leave. Each <old>=<new> is something the relocation replaced: the
checkout, the build folder, and the checkout folder's name in lowercase where a build tool
plugin writes to a folder of that name.

  __llvm_covmap     a list that names the same files in other bytes: with room left at its end,
                    or with names relative to a directory
  __llvm_prf_names  the name of a function that is private to its file, which begins with the
                    file's path; the relocated file keeps the old path there
  __llvm_prf_data   the hash of such a name
  __llvm_covfun     the hash of such a name, and the hash of a list that has other bytes

Whatever else differs is counted in capitals, with one file as an example."""
import collections
import hashlib
import os
import struct
import sys
import zlib

THIN = b'\xcf\xfa\xed\xfe'


def uleb(data, at):
    value = shift = 0
    while True:
        byte = data[at]
        at += 1
        value |= (byte & 0x7f) << shift
        shift += 7
        if not byte & 0x80:
            return value, at


def sections(data):
    """The kind of a thin 64-bit Mach-O file and its sections with content: name -> (offset, size)."""
    kind, count = struct.unpack_from('<II', data, 12)
    out, at = {}, 32
    for _ in range(count):
        command, length = struct.unpack_from('<II', data, at)
        if command == 0x19:
            for index in range(struct.unpack_from('<I', data, at + 64)[0]):
                entry = at + 72 + 80 * index
                name = data[entry:entry + 16].rstrip(b'\0').decode()
                size, = struct.unpack_from('<Q', data, entry + 40)
                offset, = struct.unpack_from('<I', data, entry + 48)
                if offset:
                    out[name] = (offset, size)
        at += length
    return kind, out


def files_with_coverage(root):
    """(path below the root, bytes, kind, sections) of every thin Mach-O file with coverage data."""
    for folder, _, names in os.walk(root):
        for name in names:
            path = os.path.join(folder, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, 'rb') as handle:
                    if handle.read(4) != THIN:
                        continue
                    handle.seek(0)
                    data = handle.read()
            except OSError:
                continue
            kind, table = sections(data)
            if '__llvm_covmap' in table:
                yield path[len(root):], data, kind, table


def lists(data, offset, size):
    """The lists of a section: (bytes as stored, names or None, version), or a reason as text.

    A list and the padding after it are aligned to eight bytes from the start of the section."""
    out, at, end = [], offset, offset + size
    while at + 16 <= end and any(data[at:end]):
        records, length, coverage, version = struct.unpack_from('<IIII', data, at)
        if records or coverage or version not in (5, 6) or at + 16 + length > end:
            return 'list with %d records, %d bytes of mappings, version %d, %d of %d bytes' % (
                records, coverage, version, length, end - at - 16)
        region = data[at + 16:at + 16 + length]
        try:
            count, position = uleb(region, 0)
            plain, position = uleb(region, position)
            packed, position = uleb(region, position)
            raw = zlib.decompress(region[position:position + packed]) if packed else region[position:position + plain]
            names, cursor = [], 0
            for _ in range(count):
                name, cursor = uleb(raw, cursor)
                names.append(raw[cursor:cursor + name])
                cursor += name
            shape = (bool(packed), position + (packed or plain) < len(region))
        except Exception:
            names, shape = None, None
        out.append((region, names, shape))
        at += 16 + length
        at += -(at - offset) % 8
    return out


def records(data, offset, size):
    """The function records of a section: (name hash, hash of the code, list hash, mappings), or None."""
    out, at, end = [], offset, offset + size
    while at + 28 <= end and any(data[at:end]):
        length, = struct.unpack_from('<I', data, at + 8)
        if at + 28 + length > end:
            return None
        out.append((data[at:at + 8], data[at + 12:at + 20], data[at + 20:at + 28], data[at + 28:at + 28 + length]))
        at += 28 + length
        at += -(at - offset) % 8
    return out


def function_names(data, offset, size):
    """The names in a section of names: chunks of two lengths and the names, compressed or not."""
    out, at, end = [], offset, offset + size
    while at < end:
        plain, at = uleb(data, at)
        packed, at = uleb(data, at)
        raw = zlib.decompress(data[at:at + packed]) if packed else data[at:at + plain]
        at += packed or plain
        out += raw.split(b'\x01')
        while at < end and data[at] == 0:
            at += 1
    return out


def resolved(names):
    """The files as a reader takes them: relative names joined to the first entry, which is no file."""
    return [name if name.startswith(b'/') else os.path.normpath(os.path.join(names[0], name)) for name in names[1:]]


def short_hash(data):
    return hashlib.md5(data).digest()[:8]


def walk(root):
    files = collections.Counter()
    counts = collections.Counter()
    problems = collections.defaultdict(list)
    for path, data, kind, table in files_with_coverage(root):
        files['object files' if kind == 1 else 'linked files'] += 1
        found = lists(data, *table['__llvm_covmap'])
        if isinstance(found, str):
            problems['lists that cannot be walked'].append((path, found))
            continue
        known = set()
        for region, names, shape in found:
            known.add(short_hash(region))
            counts['lists'] += 1
            if names is None:
                problems['lists that cannot be read'].append((path, '%d bytes' % len(region)))
                continue
            compressed, room = shape
            relative = any(not name.startswith(b'/') for name in names[1:])
            counts['  ' + ('compressed' if compressed else 'not compressed')
                   + (', names relative to a directory' if relative else '')
                   + (', room left at the end' if room else '')] += 1
        if '__llvm_covfun' not in table:
            continue
        functions = records(data, *table['__llvm_covfun'])
        if functions is None:
            problems['function records that cannot be walked'].append((path, ''))
            continue
        counts['function records'] += len(functions)
        strangers = sum(1 for record in functions if record[2] not in known)
        if strangers:
            problems['function records that name a list their file does not have'].append((path, str(strangers)))
    print('Mach-O files with coverage data:', ', '.join('%d %s' % (files[key], key) for key in sorted(files)))
    for key in sorted(counts, key=lambda key: (key.startswith(' '), key)):
        print('%8d %s' % (counts[key], key.strip() if not key.startswith(' ') else '  ' + key.strip()))
    for key, where in problems.items():
        print('%8d files with %s' % (len(where), key))
        for path, detail in where[:4]:
            print('           %s  %s' % (path[-90:], detail))
    if not problems:
        print('every list and record can be walked, and every record names a list of its file')


def compare(relocated, native, moves):
    def moved(name):
        for old, new in moves:
            name = name.replace(old, new)
        return name

    files = collections.Counter()
    differing = collections.Counter()
    kinds = collections.Counter()
    examples = {}

    def note(kind, example=None):
        kinds[kind] += 1
        if example is not None:
            examples.setdefault(kind, example)

    for path, mine, _, table in files_with_coverage(relocated):
        other = native + path
        if not os.path.isfile(other):
            files['only in the relocated folder'] += 1
            continue
        with open(other, 'rb') as handle:
            theirs = handle.read()
        if mine == theirs:
            files['identical'] += 1
            continue
        files['different'] += 1
        _, other_table = sections(theirs)

        def content(name):
            if name not in table or name not in other_table:
                return None, None
            (a, size), (b, other_size) = table[name], other_table[name]
            return mine[a:a + size], theirs[b:b + other_size]

        for name in table:
            a, b = content(name)
            if a != b:
                differing[name] += 1

        # The lists, and which hash in the one file stands for which in the other.
        list_hashes = {}
        if '__llvm_covmap' in other_table:
            a, b = lists(mine, *table['__llvm_covmap']), lists(theirs, *other_table['__llvm_covmap'])
            if isinstance(a, str) or isinstance(b, str) or len(a) != len(b):
                note('covmap: NOT COMPARABLE', path)
            else:
                for (region, names, _), (other_region, other_names, _) in zip(a, b):
                    list_hashes[short_hash(region)] = short_hash(other_region)
                    if region == other_region:
                        note('covmap: list identical')
                    elif names is None or other_names is None:
                        note('covmap: LIST UNREADABLE', path)
                    elif names == other_names:
                        note('covmap: same names, room left at the end')
                    elif resolved(names) == resolved(other_names):
                        note('covmap: same files, names relative to a directory')
                    else:
                        note('covmap: OTHER FILES', path)

        # The names of functions: equal once the old path in them is the new one.
        name_hashes = {}
        a, b = content('__llvm_prf_names')
        if a is not None:
            try:
                a = function_names(mine, *table['__llvm_prf_names'])
                b = function_names(theirs, *other_table['__llvm_prf_names'])
            except Exception:
                a = b = None
                note('names: UNREADABLE', path)
            if a is not None:
                if a == b:
                    note('names: sections name the same')
                elif [moved(name) for name in a] == b:
                    note('names: equal once the path is the new one')
                else:
                    note('names: OTHER NAMES', path)
                for name in a:
                    if moved(name) != name:
                        name_hashes[short_hash(name)] = short_hash(moved(name))
                        kinds['names: of private functions, with a path'] += 1

        a, b = content('__llvm_covfun')
        if a is not None and a != b:
            a, b = records(mine, *table['__llvm_covfun']), records(theirs, *other_table['__llvm_covfun'])
            if a is None or b is None or len(a) != len(b):
                note('covfun: NOT COMPARABLE', path)
            else:
                for (name, code, used, mappings), (other_name, other_code, other_used, other_mappings) in zip(a, b):
                    if code != other_code or mappings != other_mappings:
                        note('covfun: RECORD WITH OTHER CONTENT', path)
                        continue
                    if name != other_name:
                        if name_hashes.get(name) == other_name:
                            note("covfun: hash of a private function's name")
                        else:
                            note('covfun: OTHER NAME HASH', path)
                    if used != other_used:
                        if list_hashes.get(used) == other_used:
                            note('covfun: hash of a list with other bytes')
                        else:
                            note('covfun: OTHER LIST HASH', path)

        a, b = content('__llvm_prf_data')
        if a is not None and a != b:
            if len(a) != len(b):
                note('data: OTHER SIZE', path)
            else:
                for at in range(0, len(a) - 7, 8):
                    if a[at:at + 8] != b[at:at + 8]:
                        if name_hashes.get(a[at:at + 8]) == b[at:at + 8]:
                            note("data: hash of a private function's name")
                        else:
                            note('data: OTHER WORD', path)

    print('Mach-O files with coverage data:', ', '.join('%d %s' % (files[key], key) for key in sorted(files)))
    print('files in which a section differs:')
    for key, count in differing.most_common():
        print('%8d  %s' % (count, key))
    print('in the sections of coverage data:')
    for key in sorted(kinds):
        print('%8d  %s%s' % (kinds[key], key, '   e.g. ' + examples[key][-100:] if key in examples else ''))


if __name__ == '__main__':
    if len(sys.argv) == 2:
        walk(sys.argv[1])
    elif len(sys.argv) > 2:
        compare(sys.argv[1], sys.argv[2], [tuple(part.encode() for part in pair.split('=', 1)) for pair in sys.argv[3:]])
    else:
        sys.exit(__doc__)
