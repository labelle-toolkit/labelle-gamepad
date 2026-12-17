#!/usr/bin/env python3
"""Build the Android e2e game's APK (#20).

    python tests/android_e2e/run.py --cli <labelle> --out <dir> [--work <dir>]

Copies this fixture to a work directory (outside the checkout, so the
`local:` gamepad dependency does not contain the game that depends on it),
points `@GAMEPAD@` at this checkout, pins the remote providers, and runs
`labelle build --platform=android`. The signed APK lands in <out>/gp20.apk.
Needs the Android SDK and NDK (`labelle android doctor` lists them).
"""
import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent


def run(argv, cwd):
    print('$', ' '.join(str(a) for a in argv), flush=True)
    result = subprocess.run([str(a) for a in argv], cwd=cwd)
    if result.returncode != 0:
        sys.exit(f'failed ({result.returncode}): {" ".join(str(a) for a in argv)}')


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--cli', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--work')
    a = p.parse_args()
    cli = Path(a.cli).resolve()
    out = Path(a.out).resolve()
    work = Path(a.work).resolve() if a.work else Path(tempfile.mkdtemp(prefix='gp20-'))

    game = work / 'gp20'
    shutil.rmtree(game, ignore_errors=True)
    shutil.copytree(HERE, game, ignore=shutil.ignore_patterns('run.py', 'emulator.sh', '*.in', '.labelle'))
    project = (HERE / 'project.labelle.in').read_text().replace('@GAMEPAD@', REPO.as_posix())
    (game / 'project.labelle').write_text(project)

    run([cli, 'providers', 'resolve'], game)
    run([cli, 'providers', 'resolve', '--accept'], game)
    run([cli, 'build', '--platform=android', '--optimize=ReleaseFast'], game)

    apk = game / '.labelle/bgfx_android/zig-out/apk/game.apk'
    if not apk.is_file():
        sys.exit(f'no APK at {apk}')
    out.mkdir(parents=True, exist_ok=True)
    shutil.copy2(apk, out / 'gp20.apk')
    print(f'gp20: APK at {out / "gp20.apk"}', flush=True)


if __name__ == '__main__':
    main()
