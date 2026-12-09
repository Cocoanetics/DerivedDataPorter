#!/usr/bin/env python3
"""usage: packed-paths.py <folder> <text>…
Counts, per kind of file, the files that hold a text in the packed form of LLVM bitstream records:
every byte as a VBR6 operand, twelve bits, at any bit offset."""
import collections, concurrent.futures, mmap, os, sys

def packings(text):
    """For each of the 8 bit offsets: (offset of the needle in bytes, needle, first byte, its mask, last byte, its mask, length)."""
    result = []
    for shift in range(8):
        bits = shift + 12 * len(text)
        size = (bits + 7) // 8
        value = mask = 0
        for index, byte in enumerate(text):
            unit = ((byte & 31) | 32) | ((byte >> 5) << 6)
            value |= unit << (shift + 12 * index)
            mask |= 0xfff << (shift + 12 * index)
        packed, masks = value.to_bytes(size, 'little'), mask.to_bytes(size, 'little')
        first = 0 if masks[0] == 0xff else 1
        last = size if masks[-1] == 0xff else size - 1
        result.append((first, packed[first:last], packed, masks))
    return result

def count(path, patterns):
    try:
        if os.path.getsize(path) < 16: return 0
        with open(path, 'rb') as handle, mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as data:
            hits = 0
            for first, needle, packed, masks in patterns:
                position = data.find(needle)
                while position >= 0:
                    start = position - first
                    if start >= 0 and start + len(packed) <= len(data) and \
                       all((data[start + i] & masks[i]) == packed[i] for i in (0, len(packed) - 1)):
                        hits += 1
                    position = data.find(needle, position + 1)
            return hits
    except (OSError, ValueError):
        return 0

def kind(name):
    base = os.path.basename(name)
    return base.rsplit('.', 1)[-1] if '.' in base else '(none)'

if __name__ == '__main__':
    root, texts = sys.argv[1], [t.encode() for t in sys.argv[2:]]
    patterns = [p for text in texts for p in packings(text)]
    files = [os.path.join(folder, name) for folder, _, names in os.walk(root) for name in names
             if not os.path.islink(os.path.join(folder, name))]
    with concurrent.futures.ProcessPoolExecutor(8) as pool:
        counts = list(pool.map(count, files, [patterns] * len(files), chunksize=64))
    per_kind, occurrences, examples = collections.Counter(), collections.Counter(), []
    for path, hits in zip(files, counts):
        if hits:
            per_kind[kind(path)] += 1; occurrences[kind(path)] += hits
            if len(examples) < 6: examples.append(f'{hits:4} {path[len(root):][-120:]}')
    print(f'{len(files)} files searched; with a packed occurrence: {sum(per_kind.values())}')
    for key, files_with in per_kind.most_common(): print(f'   .{key}: {files_with} files, {occurrences[key]} occurrences')
    for line in examples: print('     ', line)
