#!/usr/bin/env python3
"""Run example/integration_test/device_integration_test.dart group by group on one device.

The full file hangs when run in one go (see CONTRIBUTING / project notes), so each group is a
separate `flutter test --plain-name` with its own timeout. A failed group is retried once; a
group that passes on retry is reported as FLAKY (green but visible).

Every run's full output is written to --log-dir (default: device-test-logs/), and a failure
that matched no test line prints the last lines of that output, so a build or launch error is
visible instead of "unknown failure". If the first group fails before any test started (a
build, install or launch problem), the remaining groups are skipped: each of them would fail
the same way, and running them all took the nightly job about 40 minutes.

Usage: scripts/run_device_groups.py <flutter-device-id> [--only "Group A,Group B"]
       [--timeout 900] [--log-dir DIR]
Exit code is non-zero if any group failed twice, or the first group could not start.
"""
import argparse, os, re, subprocess, sys, time

TAIL_LINES = 40

# Android-only/iOS-only groups simply report "no tests" on the other platform; that is not a failure.
GROUPS = ['issue_84:', 'Trigger Types', 'ExistingPolicy', 'Constraints', 'All Workers',
          'TLS Certificate Pinning', 'Task Chains', 'Tags', 'Cancellation',
          'Events and Progress Streams', 'DartWorker Constraint and Delay Enforcement',
          'Custom Native Workers', 'New v1.1 Features', 'Tag utilities', 'Error resilience',
          'Task status lifecycle', 'Trigger type acceptance', 'Battery restriction diagnostics',
          'Issue #62', 'Issue #36', 'Concurrent tasks', 'Chain data flow', 'Issue #38/#39',
          'Issue #57', 'v1_5_0',
          'Issue #102', 'v1_12_0', 'Add-on regressions']


def slug(group, attempt):
    return re.sub(r'[^A-Za-z0-9]+', '_', group).strip('_') + f'.{attempt}.log'


def classify(out, returncode):
    """Returns (status, note, started). `started` is False when no test ever ran."""
    started = re.search(r'^\d+:\d+ \+\d+', out, re.M) is not None
    if 'All tests passed' in out:
        return 'pass', '', True
    if 'No tests ran' in out or ('+0' in out and 'Some tests failed' not in out and '[E]' not in out):
        return 'none', 'no tests for this platform', True
    fails = [l.strip()[-160:] for l in out.splitlines() if '[E]' in l or 'Some tests failed' in l]
    if fails:
        return 'fail', ' | '.join(fails[-2:]), started
    return 'fail', f'no test result (exit {returncode}); see log', started


def run(group, device, timeout, cwd, log_dir, attempt):
    log_path = os.path.join(log_dir, slug(group, attempt))
    cmd = ['flutter', 'test', 'integration_test/device_integration_test.dart', '-d', device,
           '--plain-name', group]
    try:
        r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)
        out, code = r.stdout + r.stderr, r.returncode
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b'').decode(errors='replace') if isinstance(e.stdout, bytes) else (e.stdout or '')
        out += (e.stderr or b'').decode(errors='replace') if isinstance(e.stderr, bytes) else (e.stderr or '')
        with open(log_path, 'w') as f:
            f.write(out)
        return 'timeout', f'timeout after {timeout}s', bool(re.search(r'^\d+:\d+ \+\d+', out, re.M))
    with open(log_path, 'w') as f:
        f.write(out)
    status, note, started = classify(out, code)
    if status == 'fail' and note.startswith('no test result'):
        tail = '\n'.join(out.splitlines()[-TAIL_LINES:])
        print(f'--- last {TAIL_LINES} lines of {log_path} ---\n{tail}\n--- end ---', flush=True)
    return status, note, started


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('device')
    ap.add_argument('--only', default='')
    ap.add_argument('--timeout', type=int, default=900)
    ap.add_argument('--log-dir', default='device-test-logs')
    a = ap.parse_args()
    log_dir = os.path.abspath(a.log_dir)
    os.makedirs(log_dir, exist_ok=True)
    groups = [g for g in a.only.split(',') if g] or GROUPS
    cwd = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'example')
    rows, failed = [], False
    for i, g in enumerate(groups):
        t = time.time()
        status, note, started = run(g, a.device, a.timeout, cwd, log_dir, 1)
        if status in ('fail', 'timeout'):
            status2, note2, started2 = run(g, a.device, a.timeout, cwd, log_dir, 2)
            started = started or started2
            if status2 == 'pass':
                status, note = 'FLAKY', f'failed once ({note}), passed on retry'
            else:
                status, note, failed = 'FAIL', note2 or note, True
        rows.append((g, status, int(time.time() - t), note))
        print(f'{g}: {status} ({int(time.time() - t)}s) {note}', flush=True)
        if i == 0 and status == 'FAIL' and not started:
            for rest in groups[1:]:
                rows.append((rest, 'SKIPPED', 0, 'first group never started a test'))
            print('First group never started a test: build, install or launch problem. '
                  f'Skipping the other {len(groups) - 1} groups; see {log_dir}.', flush=True)
            break
    summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary:
        with open(summary, 'a') as f:
            f.write(f'### Device tests on `{a.device}`\n\n| group | result | s | note |\n|---|---|---|---|\n')
            for g, s, secs, n in rows:
                f.write(f'| {g} | {s} | {secs} | {n} |\n')
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
