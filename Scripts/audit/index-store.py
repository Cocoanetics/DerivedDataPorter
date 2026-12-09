#!/usr/bin/env python3
"""usage: index-store.py <index store>…   (the folder that holds v5)
Reads every unit of each store with the toolchain's libIndexStore and reports whether all units
open, whether the units and records they depend on exist, and whether the files they name exist."""
import ctypes, os, subprocess, sys

swift = subprocess.run(['xcrun', '--find', 'swift'], capture_output=True, text=True).stdout.strip()
lib = ctypes.CDLL(os.path.join(os.path.dirname(os.path.dirname(swift)), 'lib', 'libIndexStore.dylib'))

class Ref(ctypes.Structure):
    _fields_ = [('data', ctypes.c_void_p), ('length', ctypes.c_size_t)]
    def text(self): return ctypes.string_at(self.data, self.length).decode('utf-8', 'replace') if self.data else ''

P = ctypes.c_void_p
lib.indexstore_store_create.restype = P; lib.indexstore_store_create.argtypes = [ctypes.c_char_p, ctypes.POINTER(P)]
UNIT = ctypes.CFUNCTYPE(ctypes.c_bool, P, Ref)
lib.indexstore_store_units_apply_f.argtypes = [P, ctypes.c_uint, P, UNIT]
lib.indexstore_unit_reader_create.restype = P; lib.indexstore_unit_reader_create.argtypes = [P, ctypes.c_char_p, ctypes.POINTER(P)]
lib.indexstore_unit_reader_dispose.argtypes = [P]
for name in ('main_file', 'output_file', 'working_dir', 'sysroot_path', 'module_name'):
    f = getattr(lib, 'indexstore_unit_reader_get_' + name); f.restype = Ref; f.argtypes = [P]
DEP = ctypes.CFUNCTYPE(ctypes.c_bool, P, P)
lib.indexstore_unit_reader_dependencies_apply_f.argtypes = [P, P, DEP]
lib.indexstore_unit_dependency_get_kind.restype = ctypes.c_int; lib.indexstore_unit_dependency_get_kind.argtypes = [P]
for name in ('name', 'filepath'):
    f = getattr(lib, 'indexstore_unit_dependency_get_' + name); f.restype = Ref; f.argtypes = [P]
lib.indexstore_record_reader_create.restype = P; lib.indexstore_record_reader_create.argtypes = [P, ctypes.c_char_p, ctypes.POINTER(P)]
lib.indexstore_record_reader_dispose.argtypes = [P]

for path in sys.argv[1:]:
    error = P()
    store = lib.indexstore_store_create(path.encode(), ctypes.byref(error))
    if not store: print(path, 'cannot be opened'); continue
    names = []
    lib.indexstore_store_units_apply_f(store, 1, None, UNIT(lambda _, ref: names.append(ref.text()) or True))
    known = set(names)
    unreadable = unit_deps = unit_missing = record_deps = record_missing = record_unreadable = 0
    files, outputs, checked = set(), set(), set()
    for name in names:
        reader = lib.indexstore_unit_reader_create(store, name.encode(), ctypes.byref(error))
        if not reader: unreadable += 1; continue
        outputs.add(lib.indexstore_unit_reader_get_output_file(reader).text())
        for getter in ('main_file', 'working_dir', 'sysroot_path'):
            value = getattr(lib, 'indexstore_unit_reader_get_' + getter)(reader).text()
            if value.startswith('/'): files.add(value)
        deps = []
        def visit(_, dep):
            deps.append((lib.indexstore_unit_dependency_get_kind(dep), lib.indexstore_unit_dependency_get_name(dep).text(),
                         lib.indexstore_unit_dependency_get_filepath(dep).text()))
            return True
        lib.indexstore_unit_reader_dependencies_apply_f(reader, None, DEP(visit))
        for kind, dep_name, dep_path in deps:
            if dep_path.startswith('/'): files.add(dep_path)
            if kind == 1:
                unit_deps += 1
                if dep_name not in known: unit_missing += 1
            elif kind == 2:
                record_deps += 1
                if dep_name not in checked:
                    checked.add(dep_name)
                    record = lib.indexstore_record_reader_create(store, dep_name.encode(), ctypes.byref(error))
                    if record: lib.indexstore_record_reader_dispose(record)
                    else: record_unreadable += 1
        lib.indexstore_unit_reader_dispose(reader)
    gone = [f for f in files if not os.path.exists(f)]
    print(f'{path}\n   {len(names)} units, unreadable {unreadable}; output paths {len(outputs)};'
          f' dependencies on units {unit_deps}, of them without a unit {unit_missing};'
          f' on records {record_deps} ({len(checked)} records), unreadable {record_unreadable};'
          f' files named {len(files)}, not on disk {len(gone)}')
    for example in sorted(gone)[:3]: print('      not on disk:', example[:200])
