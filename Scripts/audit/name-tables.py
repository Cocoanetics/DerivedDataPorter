#!/usr/bin/env python3
"""Checks the name tables beside the debug info of every Mach-O image under a folder.

usage: name-tables.py <folder> [<native folder>]

A debugger finds a name in these hash tables without reading the debug info: `__apple_names`,
`__apple_types`, `__apple_namespac` and `__apple_objc` before DWARF 5, `__debug_names` since. An
entry lies under the hash of its name, so a name whose bytes were replaced in place lies at the
wrong place. Counts the tables and the names in them, and lists the names that lie under another
hash than their own. Slices of universal files and members of static libraries are looked into.
With a native folder, also how many tables equal the one in the file of the same path there."""
import collections
import concurrent.futures
import os
import struct
import sys

THIN, UNIVERSAL, ARCHIVE = b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'!<arch>\n'
WIDTHS = {0x0b: 1, 0x05: 2, 0x06: 4, 0x07: 8}


def images(data, start, end):
    """Where the 64-bit Mach-O images begin between start and end."""
    if data[start:start + 4] == THIN:
        return [start]
    found = []
    if data[start:start + 4] == UNIVERSAL:
        count = struct.unpack_from('>I', data, start + 4)[0]
        for index in range(count if count < 32 else 0):
            offset, size = struct.unpack_from('>II', data, start + 8 + 20 * index + 8)
            found += images(data, start + offset, start + offset + size)
    elif data[start:start + 8] == ARCHIVE:
        position = start + 8
        while position + 60 <= end and data[position + 58:position + 60] == b'`\n':
            name, size = data[position:position + 16].rstrip(), int(data[position + 48:position + 58])
            content = position + 60 + (int(name[3:]) if name.startswith(b'#1/') else 0)
            if data[content:content + 4] == THIN:
                found.append(content)
            position += 60 + size + (size & 1)
    return found


def sections(data, image):
    """Name -> bytes for the sections with debug info of the image that begins at `image`."""
    found = collections.OrderedDict()
    count = struct.unpack_from('<I', data, image + 16)[0]
    position = image + 32
    for _ in range(count):
        command, length = struct.unpack_from('<II', data, position)
        if command == 0x19:
            for index in range(struct.unpack_from('<I', data, position + 64)[0]):
                at = position + 72 + 80 * index
                if data[at + 16:at + 32].rstrip(b'\0') == b'__DWARF':
                    size, offset = struct.unpack_from('<QI', data, at + 40)
                    found[data[at:at + 16].rstrip(b'\0').decode()] = data[image + offset:image + offset + size]
        position += length
    return found


def string(pool, offset):
    return pool[offset:pool.index(b'\0', offset)]


def plain(name):
    """The hash of the four older tables."""
    value = 5381
    for byte in name:
        value = (value * 33 + byte) & 0xffffffff
    return value


def fold(character):
    if character in 'İı':
        return 'i'
    folded = character.casefold()
    if len(folded) == 1:
        return folded
    lowered = character.lower()
    return lowered if len(lowered) == 1 else character


def folding(name):
    """The hash of `__debug_names`, which ignores case."""
    if max(name, default=0) >= 0x80:
        try:
            name = ''.join(fold(character) for character in name.decode('utf-8')).encode('utf-8')
        except UnicodeDecodeError:
            pass
        return plain(name)
    return plain(name.lower())


def led(buckets, hashes, first):
    """Whether the buckets lead to every hash; `first` is the number of the first hash."""
    expected = [None] * len(buckets)
    last = -1
    for index, value in enumerate(hashes):
        bucket = value % len(buckets)
        if bucket < last:
            return False
        if expected[bucket] is None:
            expected[bucket] = index + first
        last = bucket
    empty = 0 if first else 0xffffffff
    return all(stored == (empty if wanted is None else wanted) for stored, wanted in zip(buckets, expected))


def older(table, pool):
    """(hash, name) of every name in one of the four older tables, and whether the buckets lead to them."""
    magic, version, function, bucket_count, hash_count, header = struct.unpack_from('<IHHIII', table, 0)
    if magic != 0x48415348 or version != 1 or function != 0:
        raise ValueError('not a table of the known kind')
    atoms = struct.unpack_from('<I', table, 24)[0]
    width = sum(WIDTHS[struct.unpack_from('<HH', table, 28 + 4 * index)[1]] for index in range(atoms))
    at = 20 + header
    buckets = struct.unpack_from('<%dI' % bucket_count, table, at)
    hashes = struct.unpack_from('<%dI' % hash_count, table, at + 4 * bucket_count)
    starts = struct.unpack_from('<%dI' % hash_count, table, at + 4 * bucket_count + 4 * hash_count)
    names = []
    for value, position in zip(hashes, starts):
        while True:
            offset = struct.unpack_from('<I', table, position)[0]
            if offset == 0:
                break
            names.append((value, string(pool, offset)))
            position += 8 + struct.unpack_from('<I', table, position + 4)[0] * width
    return names, led(buckets, hashes, 0) if bucket_count else True


def newer(table, pool):
    """The same for `__debug_names`, which holds one unit after another."""
    names, sound, position = [], True, 0
    while position + 36 <= len(table):
        length, version, _, units, local, foreign, bucket_count, name_count, _, augmentation = \
            struct.unpack_from('<IHHIIIIIII', table, position)
        if length == 0xffffffff or version != 5:
            raise ValueError('not a table of the known kind')
        at = position + 36 + (augmentation + 3) // 4 * 4 + 4 * units + 4 * local + 8 * foreign
        buckets = struct.unpack_from('<%dI' % bucket_count, table, at)
        at += 4 * bucket_count
        hashes = struct.unpack_from('<%dI' % name_count, table, at) if bucket_count else ()
        offsets = struct.unpack_from('<%dI' % name_count, table, at + 4 * len(hashes))
        names += [(value, string(pool, offset)) for value, offset in zip(hashes, offsets)]
        sound = sound and (led(buckets, hashes, 1) if bucket_count else True)
        position += 4 + length
    return names, sound


def check(pair):
    path, twin_path = pair
    count, stale = collections.Counter(), []
    try:
        with open(path, 'rb') as file:
            if file.read(8)[:4] not in (THIN, UNIVERSAL, ARCHIVE[:4]):
                return count, stale
            file.seek(0)
            data = file.read()
        twin = open(twin_path, 'rb').read() if twin_path and os.path.isfile(twin_path) else None
    except OSError:
        return count, stale
    try:
        found = [sections(data, image) for image in images(data, 0, len(data))]
        twins = [sections(twin, image) for image in images(twin, 0, len(twin))] if twin is not None else []
    except (struct.error, ValueError):
        return count, stale
    for index, image in enumerate(found):
        for name, table in image.items():
            if not (name.startswith('__apple_') or name == '__debug_names') or '__debug_str' not in image:
                continue
            kind = 'DWARF 5' if name == '__debug_names' else 'older'
            count[kind, 'tables'] += 1
            try:
                names, sound = (newer if kind == 'DWARF 5' else older)(table, image['__debug_str'])
            except (struct.error, ValueError, KeyError):
                count[kind, 'tables that cannot be read'] += 1
                continue
            hashed = folding if kind == 'DWARF 5' else plain
            wrong = [text for value, text in names if hashed(text) != value]
            count[kind, 'names'] += len(names)
            count[kind, 'names under another hash'] += len(wrong)
            count[kind, 'tables with such a name'] += bool(wrong)
            count[kind, 'tables whose buckets do not lead to every hash'] += not sound
            stale += [(path, text) for text in wrong[:2]]
            if twin is not None:
                same = index < len(twins) and twins[index].get(name) == table
                count[kind, 'tables equal to the native one'] += same
                count[kind, 'tables that differ from the native one'] += not same
    return count, stale


def main():
    folder = os.path.abspath(sys.argv[1])
    native = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else None
    pairs = []
    for directory, _, names in os.walk(folder):
        for name in names:
            path = os.path.join(directory, name)
            if not os.path.islink(path):
                pairs.append((path, native + path[len(folder):] if native else None))
    total, stale = collections.Counter(), []
    with concurrent.futures.ProcessPoolExecutor() as pool:
        for count, names in pool.map(check, pairs, chunksize=64):
            total.update(count)
            stale += names
    for kind, label in (('older', 'the four tables before DWARF 5'), ('DWARF 5', '__debug_names')):
        print(label)
        for (owner, what), value in sorted(total.items()):
            if owner == kind:
                print('  %-48s %d' % (what, value))
    for path, text in stale[:8]:
        print('  e.g. %s in %s' % (text[:90].decode('utf-8', 'replace'), path[len(folder) + 1:][-60:]))


if __name__ == '__main__':
    main()
