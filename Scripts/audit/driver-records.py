#!/usr/bin/env python3
"""usage: driver-records.py <relocated> <native 1> <native 2> [<checkout>]
Compares the Swift driver's incremental state (*.priors) of a relocated folder with that of two
native builds, part by part: identifiers, arguments hash, inputs and their times, declarations
with fingerprints, uses, external dependencies. With a checkout, also whether the recorded time
of every input in it is the one the file has now."""
import collections, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bitstream

def load(path):
    names, nodes, parts = [], [], collections.defaultdict(collections.Counter)
    key = None
    for _, code, ops, blob in bitstream.records(open(path, 'rb').read()):
        text = lambda index: names[index] if index < len(names) else '#%d' % index
        if code == 1: parts['compiler'][blob] += 1
        elif code == 6: names.append(blob.decode('utf-8', 'replace')); parts['identifiers'][names[-1]] += 1
        elif code == 7: parts['arguments hash'][blob] += 1; parts['input count'][ops[-1]] += 1
        elif code == 8: parts['input names'][text(ops[4])] += 1; parts['input times'][(text(ops[4]), ops[0], ops[2], ops[3])] += 1
        elif code == 2:
            node = (ops[0], ops[1], text(ops[2]), text(ops[3]), text(ops[4]), text(ops[5]))
            nodes.append(node); parts['declarations'][node[:5]] += 1; parts['fingerprints'][node] += 1
        elif code == 3: key = (ops[0], ops[1], text(ops[2]), text(ops[3]))
        elif code == 4: parts['uses'][(key, nodes[ops[0]][:5] if ops[0] < len(nodes) else ops[0])] += 1
        elif code == 5: parts['external names'][text(ops[0])] += 1; parts['external fingerprints'][(text(ops[0]), text(ops[1]))] += 1
        elif code == 9: parts['file map'][(text(ops[0]), text(ops[1]))] += 1
        else: parts['record %d' % code][tuple(ops)] += 1
    return parts

relocated, native1, native2 = sys.argv[1:4]
checkout = sys.argv[4] if len(sys.argv) > 4 else None
verdicts = collections.defaultdict(collections.Counter)
examples = collections.defaultdict(list)
files = stale = inputs = 0
for folder, _, found in os.walk(relocated):
    for name in found:
        if not name.endswith('.priors'): continue
        path = os.path.join(folder, name)
        twins = [native1 + path[len(relocated):], native2 + path[len(relocated):]]
        if not all(os.path.exists(t) for t in twins): verdicts['(file)']['no twin'] += 1; continue
        files += 1
        r, a, b = load(path), load(twins[0]), load(twins[1])
        for part in sorted(set(r) | set(a) | set(b)):
            if r[part] == a[part] == b[part]: verdict = 'equal'
            elif a[part] != b[part]: verdict = 'native builds differ'
            else:
                verdict = 'differs'
                if len(examples[part]) < 2:
                    only, gone = list((r[part] - a[part]).keys())[:1], list((a[part] - r[part]).keys())[:1]
                    examples[part].append(f'{name}: +{str(only)[:140]} -{str(gone)[:140]}')
            verdicts[part][verdict] += 1
        if checkout:
            for (source, seconds, nanoseconds, status) in r['input times']:
                if not source.startswith(checkout + '/'): continue
                inputs += 1
                info = os.stat(source) if os.path.exists(source) else None
                if info is None or (info.st_mtime_ns // 10**9, info.st_mtime_ns % 10**9) != (seconds, nanoseconds): stale += 1
print(f'{files} records with twins in both native folders')
for part, counter in sorted(verdicts.items()):
    print(f'  {part:22}', ', '.join(f'{v} {k}' for k, v in sorted(counter.items())))
for part, lines in sorted(examples.items()):
    for line in lines: print('     ', part, '|', line)
if checkout: print(f'inputs in the checkout: {inputs}, of them with another time than the file has now: {stale}')
