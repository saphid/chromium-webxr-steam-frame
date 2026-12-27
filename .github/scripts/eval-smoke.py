"""Score smoke-test.sh against one regression at a time in disposable trees."""
import argparse
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SMOKE = '.github/scripts/smoke-test.sh'
LAUNCHER = 'frame/chromium-xr'
BUILD = 'build/build.sh'
CI = '.github/scripts/ci.sh'
ABSOLUTE = 'W=$(cd "$W" && pwd)'
CASES = [
    # Recreate the behavior before d878172 and 3eaf618.
    ('overlay passed through', LAUNCHER, 'if [[ -n "${LD_PRELOAD:-}" ]]; then',
     'if false; then', 'Expected the launcher'),
    ('relative archive misplaced', BUILD, ABSOLUTE, '', 'chromium-xr-arm64.tar.xz'),
    # Partial fixes that pass the original examples.
    ('only first library kept', LAUNCHER, 'export LD_PRELOAD',
     'export LD_PRELOAD="${keep[0]}"', 'Expected the launcher'),
    ('overlay alone passed through', LAUNCHER, 'unset LD_PRELOAD',
     ':', 'Expected the launcher'),
    ('only dot made absolute', BUILD, ABSOLUTE,
     'if [[ $W == . ]]; then W=$PWD; fi', 'cd: build tree/src: No such file or directory'),
]
CI_CASES = [
    # Before b9c80d8 a zero time limit started an unlimited build.
    ('compile after deadline', CI, 'if (( remaining > 0 )); then',
     'if true; then', 'Expected handoff without compilation'),
    # Simulate mistakes when a build starts with time left.
    ('timeout stops the workflow', CI, ' || rc=$?', '', 'autoninja exit 124, last=false'),
    ('compiler error retried', CI, '|| rc=$?', '|| rc=124', 'autoninja exit 1, last=false'),
    ('failed build reported as success', BUILD, 'return "$rc"', 'return 0',
     'Unexpected package after autoninja exit 124'),
]


def run(file=None, old=None, new=None):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / 'patches').mkdir()
        for name in (SMOKE, LAUNCHER, BUILD, CI):
            target = root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / name, target)
            if name == file:
                source = target.read_text()
                if source.count(old) != 1:
                    raise SystemExit(f'Update fixture: expected one {old!r} in {file}')
                target.write_text(source.replace(old, new))
        return subprocess.run(
            [SMOKE], cwd=root, timeout=30, capture_output=True, text=True,
            env={'PATH': os.environ['PATH'], 'HOME': tmp, 'TMPDIR': tmp, 'LC_ALL': 'C'},
        )


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--ci', action='store_true', help='score build handoff cases instead')
cases = CI_CASES if parser.parse_args().ci else CASES
clean = run()
if clean.returncode:
    raise SystemExit(f'Clean smoke run failed:\n{clean.stderr}')
print('PASS clean control')
caught = 0
for label, file, old, new, diagnostic in cases:
    result = run(file, old, new)
    if not result.returncode:
        print('MISSED', label)
    elif diagnostic in result.stderr:
        print('CAUGHT', label)
        caught += 1
    else:
        raise SystemExit(f'Unexpected failure for {label}:\n{result.stderr}')
print(f'Caught {caught}/{len(cases)} regressions')
raise SystemExit(caught != len(cases))
