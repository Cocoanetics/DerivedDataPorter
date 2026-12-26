#!/usr/bin/env python3
"""usage: test-benchmark-relocation.py <scratch folder>

Exercises the benchmark with fake porter and compiler commands, without building a seed.
All fixtures and output are placed below the supplied scratch folder.
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("benchmark-relocation.sh").resolve()
SCRATCH = Path(sys.argv.pop(1)).resolve()
SCRATCH.mkdir(parents=True, exist_ok=True)

PORTER = '''#!/usr/bin/env python3
from pathlib import Path
import sys
args = sys.argv[1:]
def value(flag):
    return args[args.index(flag) + 1]
if "--prepare-index-only" in args:
    Path(value("--scan-index")).touch()
else:
    Path(value("--to-scratch-path")).mkdir(parents=True, exist_ok=True)
    print("total 1")
    print("leftovers 0")
    print("scan: fixture")
    print("timing files=1 modules=2")
'''

SWIFT = '''#!/usr/bin/env python3
from pathlib import Path
import os
import sys
args = sys.argv[1:]
root = Path(args[args.index("--scratch-path") + 1])
# A failure may happen either before or after a source was compiled.
if os.environ["FIXTURE_BUILD"] == "failed":
    print("fixture compiler failure")
    sys.exit(1)
if os.environ["FIXTURE_BUILD"] == "compiled":
    folder = root / ("out/Objects-normal/arm64" if os.environ["FIXTURE_LAYOUT"] == "swiftbuild"
                     else "arm64-apple-macosx/debug/Fixture.build")
    folder.mkdir(parents=True)
    name = "Source with space\\nand newline"
    suffix = ".o" if os.environ["FIXTURE_LAYOUT"] == "swiftbuild" else ".swift.o"
    (folder / (name + suffix)).touch()
    (folder / (name + ".dia")).touch()
    # Neither module diagnostics nor dependency scans count as source compilation.
    (folder / "Module.dia").touch()
'''


class BenchmarkTests(unittest.TestCase):
    def benchmark(self, build="incremental", layout="swiftbuild", check_build=True):
        with tempfile.TemporaryDirectory(prefix="benchmark-", dir=SCRATCH) as temporary:
            root = Path(temporary)
            source = root / "inputs" / "long-parent-folder" / "checkout"
            source.mkdir(parents=True)
            scratch = source.with_name("scratch")
            scratch.mkdir()
            commands = root / "bin"
            commands.mkdir()
            for name, contents in (("porter", PORTER), ("swift", SWIFT)):
                command = commands / name
                command.write_text(contents)
                command.chmod(0o755)
            result = subprocess.run(
                [str(SCRIPT), "--worktree", str(source), "--scratch", str(scratch),
                 "--work", str(root / "b"), "--porter", str(commands / "porter")]
                + (["--build"] if check_build else []),
                env={**os.environ, "PATH": str(commands) + os.pathsep + os.environ["PATH"],
                     "FIXTURE_BUILD": build, "FIXTURE_LAYOUT": layout},
                text=True, capture_output=True, timeout=30)
            rows = [[field.strip() for field in line.split("|")[1:-1]]
                    for line in result.stdout.splitlines() if line.startswith("| 1-porter |")]
            self.assertEqual(len(rows), 2, result.stdout + result.stderr)
            self.assertEqual([row[1] for row in rows], ["none", "index"])
            return result, rows

    def test_failed_build_is_not_zero_compiled(self):
        result, rows = self.benchmark(build="failed")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual([(row[6], row[7]) for row in rows], [("failed", "-")] * 2)
        self.assertIn("following build failed:", result.stderr)
        self.assertIn("Phases (ms):", result.stdout)

    def test_incremental_build(self):
        result, rows = self.benchmark()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([(row[6], row[7]) for row in rows], [("passed", "0")] * 2)

    def test_counts_both_build_layouts_and_unusual_filenames(self):
        for layout in ("swiftbuild", "native"):
            with self.subTest(layout=layout):
                result, rows = self.benchmark(build="compiled", layout=layout)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual([(row[6], row[7]) for row in rows], [("passed", "1")] * 2)

    def test_build_not_requested(self):
        result, rows = self.benchmark(check_build=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([(row[6], row[7]) for row in rows], [("skipped", "-")] * 2)


if __name__ == "__main__":
    unittest.main()
