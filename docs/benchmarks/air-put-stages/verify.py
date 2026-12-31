#!/usr/bin/env python3
"""Recompute the fixture digests, verify the Air PUT evidence, and print paired results.

Uses Python 3.10+ and only the standard library. No network, Git, SSH or Swift.
"""
from collections import defaultdict
import hashlib
import json
import math
from pathlib import Path
import re
import statistics

from run_sample import CASES, FLAGS, PINS, REVISION, RUNNER, schedule, sha

HERE = Path(__file__).resolve().parent
TREE = '1d06e837d28c964863c2e47e34c550b3d5d4425a'
BINARY = 'cb7115ca6a4ef55bb5b5d00b4b8e44f7c00c6c3017b17de3517875dcbfa580cf'
PUT = set("""
    putStaged putAdmissions putAbove100 putFinished putCapacityChecks putPressure
    putMissingHardLinks putPeakProgressDebtBytes putChargedBlocks putFrontBlocks
    putPreflightBlocks putRequestBlocks putRefusal putTinyACKs putTimingBackoffs
    putMaxACKMS putPeakFront putPeakHandleReservations putPeakPhaseWeight putPeakCharged
    putPeakBytes putPeakReview putPeakProgressDebt putCloseWaits putPeakCloseWaits
    putCloseWaitMS putRemainingFiles putRemainingWaits putRemainingRequests
    putRemainingProgressDebt putPeakPreflight putPreflightMS putPeakData putDataMS
    putPeakClosing putClosingMS putPeakTail putTailMS
""".split())


def require(ok, message):
    if not ok:
        raise ValueError(message)


def fixture(n):
    members = {}
    for i in range(n):
        stem = {1: '東京 notes', 2: '.hidden'}.get(i % 32, 'file')
        name = f'{stem}-{i:05d}.bin'
        prefix = ((i * 40503 + 97) % 65536).to_bytes(2, 'little')
        body = hashlib.shake_256(name.encode() + bytes([0, 2]) + bytes(7)).digest(1022)
        members[name] = [1024, hashlib.sha256(prefix + body).hexdigest()]
    require(len({digest for size, digest in members.values()}) == n, 'Fixture collision')
    return hashlib.sha256(json.dumps(members, sort_keys=True).encode()).hexdigest()


def sample(item, manifests, build):
    step = item['step']
    count, rtt, arm = schedule()[step - 1]
    row = item['result']
    lease = item['lease']
    t, s = row['times'], row['settings']
    q, net, f = row['requests'], row['network'], row['folder']
    fail = f'Observation {step}'
    require(row['case'] == f'folderput:{count}:1024:wide:{rtt}:cold' and row['label'] == arm and
            row['schema'] == 3 and row['run'] == row['position'] == 1 and row['verified'] is True and
            row['runnerSHA256'] == RUNNER and row['build'] == build, fail + ' identity')
    require(row['manifestSHA256'] == manifests[str(count)] and row['payloadBytes'] == count * 1024,
            fail + ' fixture or integrity')
    require(lease['exit'] == 0 and lease['slot'] == 'bench' and 0 < lease['hold'] < 1200 and
            lease['idleStart'] >= 55 and lease['quiet'] == (lease['idleEnd'] >= 55) and
            all(lease[k]['ac'] and lease[k]['pmsetClear'] and lease[k]['freeGiB'] >= 8 and
                not lease[k]['workers'] for k in ('begin', 'end')), fail + ' launch or host')
    require('campaign' not in row and re.fullmatch('[a-f0-9]{64}', item['rawSHA256']) and
            re.fullmatch('[a-f0-9]{64}', lease['logSHA256']), fail + ' digests')
    require(row['requestScope'] == 'transfer' and row['link'] == dict(
        mbit=0, jitterMS=0, seed=0, stallMS=0, stallEveryBytes=0, browse=False, idleBrowser=False,
        counters=True), fail + ' link')
    require(s['labPutOccupancyVersion'] == 1 and s['labPutOccupancy'] == (1 if arm == 'A' else 2)
            and s['credit'] == 1048576 and 0 < f['peakFiles'] <= s['width'] and min(f.values()) > 0,
            fail + ' settings')
    if arm == 'B':
        limits = dict(labPutMaxFilesAndDebt=160, labPutMaxFront=80, labPutMaxProbes=32,
                      labPutMaxRequests=500, labPutMinimumFiles=512, labPutRequiredCompletions=32)
        require(all(s[k] == v for k, v in limits.items()), fail + ' limits')
    fields = {k for k in t if k.startswith('put')}
    expected = set(PUT)
    if 'putRootRTTMS' in t or t['putCapacityChecks']:
        expected.add('putRootRTTMS')
    if t['putCapacityChecks']:
        require(t.get('putRootRTTMS', 0) >= 100 and arm == 'B', fail + ' eligibility')
    if t['putStaged']:
        expected.add('putPeakRequestReservations')
    if t['putAbove100']:
        expected.add('putFirstAbove100MS')
    require(fields == expected and all(math.isfinite(t[k]) and t[k] >= 0 for k in fields),
            fail + ' phase fields')
    require(t['putAdmissions'] == t['putFinished'] == count and t['putStaged'] in (0, 1) and
            0 < t['putPeakReview'] <= 160 and 0 < t['putPeakBytes'] <= s['credit'] and
            all(t[k] == 0 for k in ('putRemainingProgressDebt', 'putRemainingRequests',
                                    'putRemainingWaits', 'putRemainingFiles')), fail + ' drain')
    if t['putStaged']:
        require(arm == 'B' and rtt == 150 and s['width'] == 160 and t['putTinyACKs'] == count
                and 0 < t['putPeakCharged'] <= 160 and 0 < t['putPeakFront'] <= 80
                and 0 < t['putPeakPreflight'] <= 32 and 0 < t['putPeakHandleReservations'] <= 80
                and 0 < t['putPeakRequestReservations'] <= 500, fail + ' staged limits')
    else:
        require(t['putAbove100'] == 0 and f['peakFiles'] <= 100, fail + ' fallback')
    require(0 < t['firstMS'] <= t['lastMS'] <= t['wallMS'] and min(row['sourceCheckMS'],
            row['verifyMS'], t['stateCheckMS']) > 0 and math.isclose(row['verifiedMS'],
            t['wallMS'] + t['stateCheckMS'] + row['verifyMS'], rel_tol=0, abs_tol=1e-6),
            fail + ' timing')
    require(row['resources']['cpuMS'] > 0 and row['resources']['processPeakFootprintBytes'] > 0,
            fail + ' client resources')
    ops = q['operations']
    require(0 < q['maximumOutstanding'] <= 500 and not q['outstanding'] and
            q['total'] == sum(op['count'] for op in ops.values()) and
            all(v['count'] == sum(v['latencyHistogram']) and not v['outstanding'] and
                0 <= v['failed'] + v['eof'] <= v['count'] for v in ops.values()), fail + ' requests')
    require(all(ops[k]['count'] == count for k in ('OPEN', 'CLOSE', 'WRITE', 'HARDLINK')) and
            {k: v['failed'] for k, v in ops.items() if v['failed']} == {'LSTAT': 3 * count},
            fail + ' file operations')
    require(net['complete'] and net['client_to_server_bytes'] >= count * 1024 and net['connections'] == 1
            and net['client_to_server_bytes'] + net['server_to_client_bytes'] ==
            row['overheadBytes'] + count * 1024 and not any(net[k] for k in
            ('activeBefore', 'activeAtExit', 'errors', 'warmupErrors', 'teardownErrors')),
            fail + ' relay')
    require(math.isclose(row['meanOutstanding'], sum(v['totalLatencyUS'] for v in ops.values())
                         / (t['requestCaptureMS'] * 1000)), fail + ' mean depth')
    return count, rtt, arm


def groups(rows):
    values = defaultdict(dict)
    for item in rows:
        count, rtt, arm = schedule()[item['step']-1]
        pair = values[count, rtt, item['pair']]
        require(arm not in pair, 'Duplicate arm in pair')
        pair[arm] = item['result']
    result = defaultdict(list)
    for (count, rtt, pair), both in values.items():
        require(set(both) == {'A', 'B'}, f'Unpaired observation {count} {rtt} {pair}')
        result[count, rtt].append((both['A'], both['B']))
    return result


def engaged(row):
    t = row['times']
    return t['putStaged'] == 1 and t['putAbove100'] > 0


def print_pair_summary(name, pairs):
    a = [x['times']['wallMS']/1000 for x, _ in pairs]
    b = [y['times']['wallMS']/1000 for _, y in pairs]
    change = [x - y for x, y in zip(a, b)]
    ratio = [x/y for x, y in zip(a, b)]
    def span(values):
        return f'{statistics.median(values):.4f} [{min(values):.4f}, {max(values):.4f}]'
    print(f'{name}  n={len(pairs)}  A {span(a)} s  B {span(b)} s  '
          f'paired A-B {span(change)} s  A/B {span(ratio)}')


def audit(directory=HERE):
    meta = json.loads((directory / 'evidence.json').read_text())
    require(meta['revision'] == REVISION and meta['tree'] == TREE and meta['runnerSHA256'] == RUNNER,
            'Wrong evaluation')
    for name in ('run_sample.py', 'verify.py', 'observe_readiness.js'):
        require(sha(directory / name) == meta['digests'][name], f'Digest mismatch for {name}')
    require(meta['readiness']['monitorSHA256'] == sha(directory/'observe_readiness.js'),
            'Different readiness observer')
    build = meta['build']
    require(build['revision'] == REVISION and build['binarySHA256'] == BINARY and
            not build['dirty'] and build['pinsSHA256'] == PINS and build['flags'] == FLAGS and
            build['sourceDeltaSHA256'] == hashlib.sha256().hexdigest() and
            len(meta['dependencies']) == 9, 'Invalid build metadata')
    prior = meta['previousBuild']
    require(prior['revision'] == 'b168850533485be0390ce854e4298c781fd922d9' and prior['exit'] == 1
            and not prior['frozen'] and prior['tests'] == prior['samples'] == 0 and
            meta['buildLease']['exit'] == 0 and meta['buildLease']['idleStart'] >= 55,
            'Build ownership or result')
    tests = meta['deterministic']
    require(len(set(tests['cases'])) == tests['passed'] == 7 and tests['lease']['exit'] == 0 and
            not tests['warnings'], 'Deterministic receipt')
    rows = meta['observations']
    canonical = json.dumps(rows, sort_keys=True, separators=(',', ':'), allow_nan=False).encode()
    require(hashlib.sha256(canonical).hexdigest() == meta['observationsSHA256'],
            'Changed observation digest')
    planned = []
    base = 0
    for count, rtt, order in CASES:
        for i, arm in enumerate(order):
            planned.append((base+i+1, i//2+1, i%2+1))
        base += len(order)
    require([x['step'] for x in rows] == meta['steps'] == list(range(1, len(rows) + 1)), 'Order')
    if meta['outcome'] == 'initial-capacity-veto':
        require(len(rows) == 2 and meta['steps'] == [1, 2] and meta['heldSteps'] == list(range(3, 27)),
                'Unexpected jobs after a veto')
        a, b = [x['result']['times'] for x in rows]
        require((a['putCapacityChecks'], b['putCapacityChecks'], b['putPressure']) == (0, 1, 1)
                and all(x['result']['settings']['width'] == x['result']['folder']['peakFiles'] == 100
                        and x['result']['requests']['maximumOutstanding'] == 500 and
                        x['result']['times']['putTinyACKs'] == 1000 and
                        all(x['result']['times'][key] == 0 for key in
                            ('putRefusal', 'putMissingHardLinks', 'putTimingBackoffs'))
                        for x in rows)
                and not a['putStaged'] and not b['putStaged'] and not b['putAbove100'],
                'Initial veto classification')
        state = meta['readiness']
        require(len(state['simultaneousChecks']) >= 2 and
                all(x['thermal'] == 1 and x['pmsetNoThermalWarning'] and x['pmsetNoPerformanceWarning']
                    and x['ac'] and not x['lowPower'] for x in state['simultaneousChecks']),
                'Foreground cross-checks')
        require(state['foregroundCount'] == len(state['foreground']) == 11 and
                state['elapsedMS'] >= 599900 and state['measuredJobThermalReadings'] == 0 and
                all(x['state'] == 1 and not x['lowPower'] for x in state['foreground']) and
                all(x['state'] != 0 for x in state['notifications']) and state['endState'] == 1,
                'Incomplete or contradictory readiness evidence')
    else:
        require(meta['outcome'] == 'primary-complete' and len(rows) >= 14, 'Coverage')
    require(len(rows) == len({x['rawSHA256'] for x in rows}) == len({x['step'] for x in rows}),
            'Duplicate receipts')
    manifests = {str(count): fixture(count) for count in {n for n, _, _ in CASES}}
    require(manifests == meta['manifests'], 'Synthetic source changed')
    for item in rows:
        step = item['step']
        require((step, item['pair'], item['positionInPair']) == planned[step-1], 'Order or pairing')
        require(not item['launcherWarnings'] and item['result']['environment'] == meta['environment'],
                'Launcher or host variation')
        sample(item, manifests, build)
    require(sum(x['result']['times']['putFinished'] for x in rows) == meta['totalFiles'] and
            sum(x['result']['requests']['total'] for x in rows) == meta['totalRequests'], 'Totals')
    return rows


def main():
    rows = audit()
    print('Validated', len(rows), 'rows,', sum(x['result']['times']['putFinished'] for x in rows),
          'file transfers and', sum(x['result']['requests']['total'] for x in rows), 'requests.')
    if len(rows) == 2:
        print('One pressure-vetoed trial. Neither arm expanded. No staged speed estimate.')
        for item in rows:
            r = item['result']
            t = r['times']
            print(f"{r['label']}: {t['wallMS']/1000:.6f} s, pressure {t['putPressure']}, "
                  f"staged {t['putStaged']}, above 100 {t['putAbove100']}")
        return
    print('Median [min, max]. Positive A-B means B was quicker.')
    for (n, rtt), pairs in groups(rows).items():
        name = f'{n} files / {rtt} ms'
        print_pair_summary(name, pairs)
        active = [(a, b) for a, b in pairs if engaged(b)]
        if active and len(active) < len(pairs):
            print_pair_summary('  B expanded above 100', active)
        for a, b in pairs:
            t = b['times']
            print(f"  {a['times']['wallMS']/1000:.4f} vs {t['wallMS']/1000:.4f} s, "
                  f"B staged {t['putStaged']}, above 100 {t['putAbove100']}, "
                  f"pressure {t['putPressure']}, peak requests {b['requests']['maximumOutstanding']}")


if __name__ == '__main__':
    main()
