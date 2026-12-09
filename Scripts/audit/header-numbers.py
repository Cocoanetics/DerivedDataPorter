#!/usr/bin/env python3
"""Recomputes the numbers that name the folders of precompiled prefix headers.

usage: header-numbers.py <task-store.msgpack> [<old>=<new>…]

Xcode keeps a precompiled prefix header in
PrecompiledHeaders/SharedPrecompiledHeaders/<number>/<header>.gch. The number is a hash of the
command line of a task that compiles with the header, up to the `-include`, without the options
that do not change what a header means; of the header's path; and of the build number of the
SDK. The command lines are in the task store of a plan,
Build/Intermediates.noindex/XCBuildData/<id>.xcbuilddata/task-store.msgpack.

For every such folder the tasks name: the number computed from the first task that uses it,
whether that is the number the folder has, and with <old>=<new> pairs the number for the paths
of another place."""
import os
import plistlib
import sys

NEUTRAL = {
    '-v', '-###', '-H', '-time', '-save-temps', '-w', '-fdiagnostics-show-note-include-stack',
    '-fcolor-diagnostics', '-fno-color-diagnostics', '-fvectorize', '-flto', '-fstrict-aliasing',
    '-fno-strict-aliasing', '-fmodules-autolink', '-fmodules-validate-once-per-build-session',
}
NEUTRAL_PREFIXES = (
    '-W', '-fmacro-backtrace-limit', '-fmessage-length', '-fmodules-prune-interval', '-fmodules-prune-after',
    '-fbuild-session-timestamp',
)


def decode(data, at=0):
    """One value of the task store: a list for an array or a map, bytes for a string, else a number or None."""
    tag = data[at]
    at += 1

    def length(width):
        nonlocal at
        value = int.from_bytes(data[at:at + width], 'big')
        at += width
        return value

    def array(count):
        nonlocal at
        items = []
        for _ in range(count):
            item, at = decode(data, at)
            items.append(item)
        return items, at

    def text(count):
        return data[at:at + count], at + count

    if tag <= 0x7f:
        return tag, at
    if tag <= 0x8f:
        return array(2 * (tag & 0x0f))
    if tag <= 0x9f:
        return array(tag & 0x0f)
    if tag <= 0xbf:
        return text(tag & 0x1f)
    if tag == 0xc0:
        return None, at
    if tag in (0xc2, 0xc3):
        return tag - 0xc2, at
    if tag in (0xc4, 0xd9):
        return text(length(1))
    if tag in (0xc5, 0xda):
        return text(length(2))
    if tag in (0xc6, 0xdb):
        return text(length(4))
    if tag == 0xca:
        return None, at + 4
    if tag == 0xcb:
        return None, at + 8
    if tag in (0xcf, 0xd3):
        return length(8), at
    if tag == 0xdc:
        return array(length(2))
    if tag == 0xdd:
        return array(length(4))
    if tag == 0xde:
        return array(2 * length(2))
    if tag == 0xdf:
        return array(2 * length(4))
    if tag == 0xe0:
        return length(1), at
    raise ValueError('tag %#x at %d' % (tag, at - 1))


def number(text):
    value = 0
    for byte in text.encode():
        value = (value * 13 + byte) & 0xffffffffffffffff
    return value


def sdk_version(arguments):
    if '-isysroot' not in arguments[:-1]:
        return None
    sdk = arguments[arguments.index('-isysroot') + 1]
    try:
        with open(os.path.join(sdk, 'System/Library/CoreServices/SystemVersion.plist'), 'rb') as handle:
            return plistlib.load(handle).get('ProductBuildVersion')
    except OSError:
        return None


def text(arguments, header, version):
    line = [a for a in arguments if a not in NEUTRAL and not a.startswith(NEUTRAL_PREFIXES)]
    line.append(header)
    if '-index-store-path' in line:
        at = line.index('-index-store-path')
        del line[at:at + 2]
    if version:
        line.append('SDK_PRODUCT_BUILD_VERSION=' + version)
    return '|'.join(line)


def main():
    with open(sys.argv[1], 'rb') as handle:
        tasks, _ = decode(handle.read())
    pairs = [argument.split('=', 1) for argument in sys.argv[2:]]

    def moved(value):
        for old, new in pairs:
            value = value.replace(old, new)
        return value

    # A task has 25 fields: the fifth says what it does, `ProcessPCH <precompiled file> <header> …`
    # or `CompileC <object file> <source file> …`, the seventh is its command line.
    headers, uses = {}, {}
    for task in tasks:
        rule = [item.decode(errors='replace') for item in task[4] if isinstance(item, bytes)]
        if len(rule) > 2 and rule[0].startswith('ProcessPCH'):
            headers[rule[1]] = rule[2]
        if not rule or rule[0] != 'CompileC':
            continue
        arguments = [item[-1].decode(errors='replace') for item in task[6] if item and isinstance(item[-1], bytes)]
        for at, argument in enumerate(arguments[:-1]):
            included = arguments[at + 1]
            folder = os.path.dirname(included)
            parent, name = os.path.split(folder)
            if argument == '-include' and os.path.basename(parent) == 'SharedPrecompiledHeaders' and name.isdigit():
                uses.setdefault(folder, []).append((arguments[:at], included))
                break

    for folder, found in sorted(uses.items()):
        arguments, included = found[0]
        name = os.path.basename(folder)
        header = headers.get(included + '.gch')
        if header is None:
            print('folder %s: no task precompiles its header' % name)
            continue
        version = sdk_version(arguments)
        computed = number(text(arguments, header, version))
        print('folder %s, %s, included by %d tasks, SDK build %s' % (name, os.path.basename(header), len(found), version))
        print('   computed %d: %s' % (computed, 'the number it has' if str(computed) == name else 'DIFFERENT'))
        if pairs:
            print('   at the new place %d' % number(text([moved(a) for a in arguments], moved(header), version)))
    if not uses:
        print('no task includes a precompiled header')


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    main()
