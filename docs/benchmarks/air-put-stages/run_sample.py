#!/usr/bin/env python3
"""Run one numbered PUT trial under an existing exclusive benchmark lease.

Start in a clean checkout at the evaluation revision. Build and test the frozen
bundle first, following the instructions in AVALANCHE_AIR_PUT_STAGES.md.
Use a new private output directory. No download or real server is required.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess

REVISION = '05988cb3c0f41a6fbe070752a4d0b92bee55a8ee'
PINS = '6d110644253c1fb55a0debba24c692aff2dcb1e6619eb91ba0375f32f5cb45bc'
RUNNER = '3f42cefe37c24140a279d03a1733ea834578a844c3b10d39371b2aafb7754345'
FLAGS = ['--force-resolved-versions', '-c', 'release', '--jobs', '2', '-Xswiftc', '-enable-testing',
         '-Xswiftc', '-DREMOTEFILES_SFTP_BENCHMARK']
CASES = [(1000, 150, 'ABBAAB'), (1000, 0, 'ABBA'), (1000, 40, 'ABBA'),
         (10000, 150, 'ABBAAB'), (10000, 0, 'ABBAAB')]


def schedule():
    return [(files, rtt, mode) for files, rtt, modes in CASES for mode in modes]


def sha(file):
    d = hashlib.sha256()
    with file.open('rb') as data:
        for block in iter(lambda: data.read(1 << 20), b''):
            d.update(block)
    return d.hexdigest()


def runner_digest():
    h = hashlib.sha256()
    for name in ('benchmark_avalanche.py', 'avalanche_fixtures.py', 'avalanche_results.py',
                 'latency_proxy.py', 'test-openssh.sh'):
        h.update(name.encode() + b'\0' + bytes.fromhex(sha(Path('scripts') / name)))
    return h.hexdigest()


def command(step, arm_dir, output, port):
    count, delay, mode = schedule()[step-1]
    return mode, ['python3', '-B', 'scripts/benchmark_avalanche.py', 'run', '--arm',
                  mode + '=' + str(arm_dir), '--case', f'folderput:{count}:1024:wide:{delay}:cold',
                  '--runs', '1', '--port', str(port), '--output', str(output)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('step', type=int, choices=range(1, len(schedule())+1))
    parser.add_argument('arm_dir', type=Path)
    parser.add_argument('output_dir', type=Path)
    parser.add_argument('--port', type=int, help='First of two free loopback ports')
    args = parser.parse_args()
    os.umask(0o077)
    if os.geteuid() == 0:
        parser.error('Use the non-root fixture account')
    count, delay, mode = schedule()[args.step-1]
    port = args.port if args.port is not None else 37340 + 2*args.step
    if not 1024 <= port < 65535:
        parser.error('Two unprivileged ports required')
    directory = args.output_dir.resolve(strict=True)
    if not directory.is_dir() or directory.stat().st_uid != os.geteuid() or directory.stat().st_mode & 0o077:
        parser.error('Use a private output directory belonging to this account')
    output = directory / f's{args.step:02d}.jsonl'
    if output.exists() or output.is_symlink():
        parser.error('Use a fresh output path')
    arm_dir = args.arm_dir.resolve(strict=True)
    meta = json.loads((arm_dir / 'build.json').read_text())
    exe = arm_dir / 'AvalancheBenchmarks.xctest/Contents/MacOS/AvalancheBenchmarks'
    if (meta['revision'] != REVISION or meta['dirty'] or meta['schema'] != 3 or
            meta['sourceDeltaSHA256'] != hashlib.sha256().hexdigest() or meta['flags'] != FLAGS or
            meta['pinsSHA256'] != PINS or sha(Path('Package.resolved')) != PINS or
            meta['binarySHA256'] != sha(exe) or runner_digest() != RUNNER or
            subprocess.check_output(['git','rev-parse','HEAD'], text=True).strip() != REVISION or
            subprocess.check_output(['git','status','--porcelain'])):
        parser.error('Commit, working tree, runner, build, executable or package mismatch')
    process = subprocess.check_output([
        '/usr/bin/osascript', '-l', 'JavaScript', '-e',
        'ObjC.import("Foundation"); const p=$.NSProcessInfo.processInfo; '
        'JSON.stringify([Number(p.thermalState),Boolean(p.isLowPowerModeEnabled)])'
    ], text=True)
    power = subprocess.check_output(['/usr/bin/pmset', '-g', 'batt'], text=True)
    if json.loads(process) != [0, False] or 'AC Power' not in power:
        parser.error('Defer until the Mac is nominal and on AC with low power mode off')
    free = min(shutil.disk_usage(d).free for d in (directory, '/private/tmp', Path.cwd()))
    if free < (8 << 30) + count*(65536 + 3*1024) + (1 << 27):
        parser.error('Insufficient disk reserve')
    for p in (port, port+1):
        with socket.socket() as check:
            check.bind(('127.0.0.1', p))
    env = {k: v for k, v in os.environ.items() if not k.startswith(
        ('REMOTEFILES_', 'TEST_RUNNER_', 'SIMCTL_CHILD_', 'SSH_AUTH_SOCK',
         'XCODE_XCCONFIG_FILE', 'SWIFTPM_BUILD_DIR'))}
    mode, cmd = command(args.step, arm_dir, output, port)
    env['REMOTEFILES_AVALANCHE_PUT_OCCUPANCY'] = mode
    subprocess.run(cmd, check=True, env=env)
    rows = output.read_text().splitlines()
    if len(rows) != 1:
        raise RuntimeError('Expected exactly one observation')
    row = json.loads(rows[0])
    if (row.get('verified') is not True or row['label'] != mode or row['runnerSHA256'] != RUNNER or
            row['case'] != f'folderput:{count}:1024:wide:{delay}:cold' or row['run'] != 1 or
            row['settings']['labPutOccupancyVersion'] != 1 or row['build'] != meta or
            row['settings']['labPutOccupancy'] != (1 if mode == 'A' else 2)):
        raise RuntimeError('Recorded settings or validation differed from the launch')
    t = row['times']
    net = row['network']
    print('Arm', mode, 'wall ms', t['wallMS'], 'staged', t['putStaged'],
          'above 100', t['putAbove100'], 'pressure', t['putPressure'],
          'peak requests', row['requests']['maximumOutstanding'])
    if not net['complete'] or any(net[k] for k in ('errors', 'teardownErrors', 'warmupErrors', 'activeAtExit')):
        raise RuntimeError('Check the retained relay counters before continuing')


if __name__ == '__main__':
    main()
