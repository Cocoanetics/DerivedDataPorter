#!/usr/bin/env python3
"""Prints the commands the build system ran in the latest build of a folder, one per line.

usage: ran.py <build.db>

llbuild numbers its builds and keeps with every result the build that produced it. The commands
of the highest number are the ones that ran; everything else was up to date. A line that begins
with "C" is a command of the plan. One that begins with "X" is a task the Swift driver or the
dependency scanner asked for while the build ran: `swift-driver-invocation` plans a target,
`swift-driver-job-execution` is one of its compiler runs, `precompile-module` compiles a module.
"""
import re
import sqlite3
import struct
import sys

database = sqlite3.connect('file:' + sys.argv[1] + '?mode=ro', uri=True)
database.text_factory = bytes
latest = database.execute('select max(built_at) from rule_results').fetchone()[0]
rows = database.execute(
    'select key_names.key from rule_results join key_names on key_names.id = rule_results.key_id'
    ' where built_at = ?', (latest,))
for (key,) in rows:
    key = bytes(key)
    text = re.sub(r'[0-9a-f]{32}', '<hash>', key.decode('utf-8', 'replace'))
    if key[:1] == b'C':
        print(text[:400].replace('\n', ' '))
    elif key[:1] == b'X' and len(key) > 5:
        # The name, with its length before it, then the task: its kind is the first word in it.
        length = struct.unpack_from('<I', key, 1)[0]
        kind = re.search(rb'[a-z]+(?:-[a-z]+)+', key[5 + length:])
        name = re.sub(r'[0-9a-f]{32}', '<hash>', key[5:5 + length].decode('utf-8', 'replace'))
        print('X', kind.group().decode() if kind else '?', name[:300])
