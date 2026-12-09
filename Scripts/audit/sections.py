#!/usr/bin/env python3
"""Says where the Mach-O files differ that a comparison lists as differing.

usage: sections.py <report.tsv> <relocated> <native>

For every thin Mach-O file with the verdict `differs` in the report of compare.py: which parts
differ between the relocated and the native file. Sections are matched by name and compared by
content, so that a section that only moved counts as equal. Of an object file the parts outside
the sections are compared as well: the relocations of each section, the symbols, their names
and the load commands. Of a linked file everything outside the sections is one part,
`__LINKEDIT`, beside its identifier, `LC_UUID`."""
import collections
import struct
import sys

SEGMENT, SYMBOLS, IDENTIFIER, DATA = 0x19, 0x2, 0x1b, (0x29, 0x2e)


def parts(data):
    """(where, what) -> bytes for a thin 64-bit Mach-O file, or None for any other file."""
    if data[:4] != b'\xcf\xfa\xed\xfe':
        return None
    kind, count, size = struct.unpack_from('<III', data, 12)
    is_object = kind == 1
    out = collections.OrderedDict()
    if is_object:
        out[('outside sections', 'load commands')] = data[32:32 + size]
    offset = 32
    for _ in range(count):
        command, length = struct.unpack_from('<II', data, offset)
        if command == SEGMENT:
            segment_name = data[offset + 8:offset + 24].rstrip(b'\0').decode()
            section_count = struct.unpack_from('<I', data, offset + 64)[0]
            if section_count == 0:
                start, length_in_file = struct.unpack_from('<QQ', data, offset + 40)
                out[(segment_name, '(whole)')] = data[start:start + length_in_file]
            for index in range(section_count):
                at = offset + 72 + index * 80
                name = data[at:at + 16].rstrip(b'\0').decode()
                segment = data[at + 16:at + 32].rstrip(b'\0').decode()
                section_size, start = struct.unpack_from('<QI', data, at + 40)
                relocations_start, relocation_count, flags = struct.unpack_from('<III', data, at + 56)
                zero_filled = flags & 0xff in (1, 12, 18)
                out[(segment, name)] = b'' if zero_filled else data[start:start + section_size]
                if is_object and relocation_count:
                    out[('relocations of', segment + ',' + name)] = \
                        data[relocations_start:relocations_start + 8 * relocation_count]
        elif command == IDENTIFIER:
            out[('load command', 'LC_UUID')] = data[offset + 8:offset + 24]
        elif command == SYMBOLS and is_object:
            start, symbol_count, names_start, names_size = struct.unpack_from('<IIII', data, offset + 8)
            out[('outside sections', 'symbols')] = data[start:start + 16 * symbol_count]
            out[('outside sections', 'names of symbols')] = data[names_start:names_start + names_size]
        elif command in DATA and is_object:
            start, length_in_file = struct.unpack_from('<II', data, offset + 8)
            out[('outside sections', 'load command data %#x' % command)] = data[start:start + length_in_file]
        offset += length
    return out


def main():
    report, relocated, native = sys.argv[1:4]
    differing = collections.Counter()
    files = collections.Counter()
    beyond_debug_info = collections.Counter()
    examples = {}
    for line in open(report):
        verdict, relative = line.split('\t')[:2]
        if verdict != 'differs':
            continue
        try:
            a = parts(open(relocated + '/' + relative, 'rb').read())
            b = parts(open(native + '/' + relative, 'rb').read())
        except (FileNotFoundError, IsADirectoryError, struct.error):
            continue
        if a is None or b is None:
            continue
        kind = 'object file' if relative.endswith('.o') else 'precompiled module' if relative.endswith('.pcm') \
            else 'linked file'
        files[kind] += 1
        names = [name for name in set(a) | set(b) if a.get(name) != b.get(name)]
        for name in names:
            differing[(kind, name)] += 1
            examples.setdefault((kind, name), relative)
        if any(name[0] != '__DWARF' for name in names):
            beyond_debug_info[kind] += 1
    for kind, count in files.items():
        print('%s: %d differing files, %d of them outside the debug info' % (kind, count, beyond_debug_info[kind]))
    for (kind, name), count in sorted(differing.items(), key=lambda item: (item[0][0], -item[1])):
        print('  %-18s %-40s %5d   e.g. %s' % (kind, ','.join(name), count, examples[(kind, name)][-64:]))


main()
