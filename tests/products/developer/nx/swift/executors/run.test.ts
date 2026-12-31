import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { FileLock } from '@nx/devkit/internal';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Formatter } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const KIT = { graph: { nodes: { Kit: { name: 'Kit', type: 'lib', data: { root: '.' } } }, dependencies: {} }, project: 'Kit' } satisfies Omit<Parameters<Workspace['context']>[0], 'target'>;

const results = 'results/Kit';
const crashed = 'KitTests/First/Loops/ends()';
const sibling = 'KitTests/Second/Loops/ends()';
const neighbor = 'NeighborTests/First/Loops/ends()';
const crash = { targetName: 'KitTests', testIdentifierString: 'First/Loops/ends()', testIdentifierURL: 'test://com.apple.xcode/Kit/KitTests/First/Loops/ends()', failureText: 'The test process stopped' };
const details = { testIdentifier: crash.testIdentifierString, testIdentifierURL: crash.testIdentifierURL, testResult: 'Failed' };
const assertionFailure = { targetName: 'NeighborTests', testIdentifierString: 'First/Loops/ends()', failureText: 'Expectation failed: received 0' };
const interruption = { restart: true, failures: [crash], details, attachments: { 'original.ips': 'original crash payload' } };
const unattributed = { reason: { _tag: 'Refused', findings: ['Xcode did not identify the interrupted test'] } };
const assertion = { failures: [assertionFailure], status: 65, attachments: { 'assertion.txt': 'receiver state at failure' } };
const serial = ['-parallel-testing-enabled', 'NO'];

const it = test.extend('xcodebuild', ({ workspace, recordXcode }) =>
    (attempts: Parameters<typeof recordXcode>[0], identifiers: readonly string[] = [crashed, sibling, neighbor], errors: readonly string[] = []) => {
        const recording = recordXcode(attempts, { identifiers, errors });
        const run = (args: readonly string[] = [], options: { readonly timeLimit?: number; readonly __unparsed__?: readonly string[]; readonly results?: readonly string[] } = {}) =>
            workspace.capture(() => runExecutor({ commands: [], checks: [['xcodebuild', 'test-without-building', ...args]], results: [results], ...options }, workspace.context({ ...KIT, target: 'test' })));
        return { ...recording, run, bundles: () => readdirSync(recording.path(results)).toSorted() };
    });

// --- [TESTS] ---------------------------------------------------------------------------

test('hands SwiftLint the compiler invocations of every build so far, a failed one included, and extra arguments to xcodebuild alone', async ({ workspace }) => {
    const { root } = workspace;
    const compiled = (module: string) => `echo 'swiftc -module-name ${module} -c @${root}/${module}.SwiftFileList'`;
    const calls = join(root, 'calls.txt');
    const recorded = `printf '%s %s\\n' "\${0##*/}" "$*" >> '${calls}'`;
    workspace.write({ 'One.swift': '', 'Two.swift': '', 'One.SwiftFileList': `${root}/One.swift\n`, 'Two.SwiftFileList': `${root}/Two.swift\n` }).commands({ xcodebuild: `${recorded}\ncase "$1" in failing) ${compiled('One')}; exit 65 ;; *) ${compiled('Two')} ;; esac`, swiftlint: `${recorded}\ncat "$2"` });
    const check = (action: string, words: readonly string[]) =>
        workspace.capture(() => runExecutor({ commands: [['xcodebuild', action]], checks: [['swiftlint', 'analyze', 'Logs/Debug.log', 'One.swift', 'Two.swift']], compilerLog: 'Logs/Debug.log', refresh: { folders: [] }, __unparsed__: words }, workspace.context({ ...KIT, target: 'check' })));

    await expect(check('failing', [])).rejects.toThrow(/xcodebuild failing exited 65/v);
    await expect(check('build', ['-quiet'])).resolves.toStrictEqual({ success: true });

    expect(readFileSync(calls, 'utf-8').trim().split('\n')).toStrictEqual(['xcodebuild failing', 'xcodebuild build -quiet', `swiftlint analyze ${root}/Logs/Debug.log ${root}/One.swift ${root}/Two.swift`]);
    expect(
        readFileSync(join(root, 'Logs/Debug.log'), 'utf-8')
            .match(/(?<=-module-name )\w+/gv)
            ?.toSorted(),
    ).toStrictEqual(['One', 'Two']);
});

test('ends a check still running at its limit, with the processes it started', async ({ workspace }) => {
    const command = `mkfifo ready
trap 'wait' TERM
(
    trap 'echo stopped >> events; exit' TERM
    echo started > events
    read -rt 5 <> ready
) & wait`;

    await expect(runExecutor({ commands: [], checks: [['bash', '-c', command]], timeLimit: 0.5 }, workspace.context({ ...KIT, target: 'test-host' }))).rejects.toMatchObject({ errors: [{ reason: { _tag: 'TimedOut' } }] });
    expect(readFileSync(join(workspace.root, 'events'), 'utf-8')).toBe('started\nstopped\n');
});

test('runs and recovers from the published products of each portable build in a fresh private directory', async ({ workspace, recordXcode }) => {
    const { launches, path } = recordXcode([interruption, {}, {}], { identifiers: [crashed, sibling] });
    const products = 'Derived Data/Kit.xctestproducts';
    const command = (action: string) => ['xcodebuild', action, '-testProductsPath', products];
    const options = { commands: [command('build-for-testing')], checks: [command('test-without-building')], results: [results] };
    const context = workspace.context({ ...KIT, target: 'test' });
    const execute = () => workspace.capture(() => runExecutor(options, context));
    workspace.write({ [`${products}/origin`]: 'earlier build' });

    await expect(execute()).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Refused', findings: [crashed] } }] });
    await expect(execute()).resolves.toStrictEqual({ success: true });

    const calls = launches().filter(({ action }) => action === 'build-for-testing' || action === 'test-without-building');
    const paths = calls.flatMap(({ args }) => args.filter((_, index) => args[index - 1] === '-testProductsPath'));

    expect(calls.map(({ action }) => action)).toStrictEqual(['build-for-testing', 'test-without-building', 'test-without-building', 'build-for-testing', 'test-without-building']);
    expect(calls.map(({ origin }) => origin)).toStrictEqual([undefined, paths[0], paths[0], undefined, paths[3]]);
    expect(paths[4]).not.toBe(paths[1]);
    expect(paths).not.toContain(products);
    expect(paths).not.toContain(path(products));
    expect(paths.some((directory) => existsSync(directory))).toBe(false);
    expect(readFileSync(path(`${products}/origin`), 'utf-8')).toBe('earlier build');
});

it('keeps the original crash and the independent assertion from a survivor with the same name', async ({ xcodebuild }) => {
    const { run, runs, launches, path } = xcodebuild([{ ...interruption, status: 65 }, assertion]);
    const plan = ['-testPlan', 'Kit', '-only-test-configuration', 'Debug'];
    const args = [...plan, '-only-testing:KitTests', '-only-testing', 'NeighborTests', '-skip-testing:KitTests', '-parallel-testing-enabled', 'YES', '-retry-tests-on-failure', '-test-iterations', '5', '-test-repetition-relaunch-enabled', 'YES'];

    await expect(run(args)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 65 } }, { reason: { _tag: 'Refused', findings: [crashed] } }, { reason: { _tag: 'Exited', code: 65 } }] });
    expect(runs()).toStrictEqual([args, [...plan, ...serial, `-only-testing:${sibling}`, `-only-testing:${neighbor}`]]);
    expect(
        launches()
            .filter(({ action }) => action === 'test-details')
            .map((launch) => launch.args[launch.args.indexOf('--test-id') + 1]),
    ).toStrictEqual([crash.testIdentifierURL]);
    expect(readFileSync(path(`${results}/1.xcresult/original.ips`), 'utf-8')).toBe('original crash payload');
    expect(readFileSync(path(`${results}/2.xcresult/assertion.txt`), 'utf-8')).toBe('receiver state at failure');
});

it.for([
    { flag: '-only-testing', args: ['-only-testing:@chosen tests', '-only-testing', sibling, '-skip-testing', crashed], file: [crashed, neighbor], selected: [crashed, sibling, neighbor], retry: [`-only-testing:${sibling}`, `-only-testing:${neighbor}`] },
    { flag: '-skip-testing', args: ['-skip-testing', '@chosen tests', '-skip-testing:OtherTests'], file: [neighbor, 'ExtraTests'], selected: [crashed, sibling], retry: [`-skip-testing:${crashed}`] },
])('asks Xcode to enumerate $flag response files alongside inline selections', async ({ flag, args, file, selected, retry }, { workspace, xcodebuild }) => {
    const { run, runs, launches } = xcodebuild([interruption, {}], selected);
    workspace.write({ 'chosen tests': `\n${file.join('\n\n')}\n` });

    await expect(run(args)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Refused', findings: [crashed] } }] });

    const discovery = launches().filter(({ action }) => action === 'enumerate');

    expect(discovery.map(({ args: words }) => words.slice(1, words.indexOf('-enumerate-tests')))).toStrictEqual([args]);
    expect(discovery[0]?.args).toStrictEqual(expect.arrayContaining(['-test-enumeration-format', 'json', '-test-enumeration-style', 'flat']));
    expect(runs()).toStrictEqual([args, [...(flag === '-skip-testing' ? args : []), ...serial, ...retry]]);
});

it('narrows a configured bundle to a forwarded test and stops when no cases remain', async ({ xcodebuild }) => {
    const { run, runs, bundles } = xcodebuild([interruption]);
    const selected = ['-only-testing', crashed];

    await expect(run(['-only-testing:KitTests'], { __unparsed__: selected })).rejects.toMatchObject({ errors: [{ reason: { findings: [crashed] } }] });
    expect(runs()).toStrictEqual([selected]);
    expect(bundles()).toStrictEqual(['1.xcresult']);
});

it('keeps only the selected suite’s survivors on a forwarded inclusion', async ({ xcodebuild }) => {
    const remaining = 'KitTests/First/Loops/continues()';
    const { run, runs } = xcodebuild([interruption, {}], [crashed, sibling, neighbor, 'KitTests/FirstAid/loops()', remaining]);
    const selected = ['-only-testing:KitTests/First'];

    await expect(run(['-only-testing', 'KitTests'], { __unparsed__: selected })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Refused', findings: [crashed] } }] });
    expect(runs()).toStrictEqual([selected, [...serial, `-only-testing:${remaining}`]]);
});

it.for([
    { selection: 'KitTests', finding: crashed, retry: [...serial, '-skip-testing:NeighborTests', `-skip-testing:${crashed}`] },
    { selection: 'KitTests/First', finding: 'Xcode did not identify the interrupted test', retry: ['-only-testing:KitTests/First', ...serial] },
])('keeps recovery within $selection when enumeration lists only bundles', async ({ selection, finding, retry }, { xcodebuild }) => {
    const { run, runs } = xcodebuild([interruption, {}], ['KitTests', 'NeighborTests']);
    const args = [`-only-testing:${selection}`];

    await expect(run(args)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Refused', findings: [finding] } }] });
    expect(runs()).toStrictEqual([args, retry]);
});

it('removes each interrupted case once across three attempts with a single enumeration', async ({ xcodebuild }) => {
    const second = { ...crash, testIdentifierString: 'Second/Loops/ends()', testIdentifierURL: 'test://com.apple.xcode/Kit/KitTests/Second/Loops/ends()' };
    const third = { ...crash, targetName: 'NeighborTests', testIdentifierURL: 'test://com.apple.xcode/Kit/NeighborTests/First/Loops/ends()' };
    const { run, runs, launches, bundles } = xcodebuild(
        [crash, second, third].map((failure) => ({ restart: true, failures: [failure], details: { testIdentifier: failure.testIdentifierString, testIdentifierURL: failure.testIdentifierURL, testResult: 'Failed' } })),
        [crashed, sibling, neighbor, 'KitTests/Remaining/works()'],
    );
    const args = ['-skip-testing', 'UnrelatedTests'];

    await expect(run(args)).rejects.toMatchObject({ errors: [{ reason: { findings: [crashed] } }, { reason: { findings: [sibling] } }, { reason: { findings: [neighbor] } }] });
    expect(runs()).toStrictEqual([args, [...args, ...serial, `-skip-testing:${crashed}`], [...args, ...serial, `-skip-testing:${crashed}`, `-skip-testing:${sibling}`]]);
    expect(launches().filter(({ action }) => action === 'enumerate')).toHaveLength(1);
    expect(bundles()).toStrictEqual(['1.xcresult', '2.xcresult', '3.xcresult']);
});

it.for([
    { source: 'a restart without a bundle', attempt: { restart: true, missing: true }, issues: [{ reason: { _tag: 'Missing' } }] },
    { source: 'an unreadable summary', attempt: { restart: true, attachments: { 'summary.json': '{' } }, issues: [{ reason: { _tag: 'Undecodable' } }] },
    { source: 'a restart with no failures', attempt: { restart: true }, issues: [] },
    { source: 'an argument of a parameterized test', attempt: { ...interruption, details: { ...details, arguments: [{ value: '1' }] } }, issues: [] },
    { source: 'a different suite in the details', attempt: { ...interruption, details: { ...details, testIdentifier: 'Second/Loops/ends()' } }, issues: [] },
    { source: 'a mismatched case URL', attempt: { ...interruption, details: { ...details, testIdentifierURL: `${crash.testIdentifierURL}/other` } }, issues: [] },
    { source: 'a passed case in the details', attempt: { ...interruption, details: { ...details, testResult: 'Passed' } }, issues: [] },
    { source: 'duplicate selector rows', attempt: interruption, identifiers: [crashed, crashed, sibling], issues: [{ reason: { _tag: 'Ambiguous', candidates: [crashed, crashed] } }] },
    { source: 'two distinct result identities', attempt: { ...interruption, failures: [crash, { ...crash, testIdentifierURL: `${crash.testIdentifierURL}/case` }] }, issues: [{ reason: { _tag: 'Ambiguous' } }] },
    { source: 'incomplete discovery', attempt: interruption, errors: ['discovery interrupted'], issues: [{ reason: { _tag: 'Refused', findings: ['discovery interrupted'] } }] },
])('preserves the selection and retries only once after $source', async ({ attempt, identifiers, errors, issues }, { xcodebuild }) => {
    const { run, runs } = xcodebuild([attempt, { restart: true }], identifiers, errors);
    const args = ['-only-testing', 'KitTests', '-only-testing:NeighborTests'];

    await expect(run(args)).rejects.toMatchObject({ errors: [unattributed, ...issues, unattributed] });
    expect(runs()).toStrictEqual([args, [...args, ...serial]]);
});

it.for([
    { source: 'no bundle', attempt: { missing: true }, tag: 'Missing' },
    { source: 'no cases', attempt: { totalTestCount: 0 }, tag: 'Refused' },
    { source: 'only skipped cases', attempt: { totalTestCount: 3, skippedTests: 3 }, tag: 'Refused' },
])('rejects a successful launch with $source', async ({ attempt, tag }, { xcodebuild }) => {
    const { run, runs } = xcodebuild([attempt]);

    await expect(run()).rejects.toMatchObject({ errors: [{ reason: { _tag: tag } }] });
    expect(runs()).toStrictEqual([[]]);
});

it('keeps the initial crash bundle when recovery fails before producing a bundle', async ({ xcodebuild }) => {
    const { run, path, bundles } = xcodebuild([interruption, { missing: true, status: 70 }]);

    await expect(run()).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Refused', findings: [crashed] } }, { reason: { _tag: 'Exited', code: 70 } }] });
    expect(readFileSync(path(`${results}/1.xcresult/original.ips`), 'utf-8')).toBe('original crash payload');
    expect(bundles()).toStrictEqual(['1.xcresult']);
});

it('replaces only this plan’s result directory on a fresh success and an early failure', async ({ xcodebuild, workspace }) => {
    const { run, path, bundles } = xcodebuild([interruption, {}, {}, { missing: true, status: 66 }]);
    workspace.write({ 'results/Other/1.xcresult/attachment': 'other plan' });

    await expect(run()).rejects.toThrow(crashed);
    expect(bundles()).toStrictEqual(['1.xcresult', '2.xcresult']);
    await expect(run()).resolves.toStrictEqual({ success: true });
    expect(bundles()).toStrictEqual(['1.xcresult']);
    await expect(run()).rejects.toThrow(/exited 66/v);
    expect(bundles()).toStrictEqual([]);
    expect(readFileSync(path('results/Other/1.xcresult/attachment'), 'utf-8')).toBe('other plan');
});

it('leaves a pre-existing caller bundle alone when Xcode cannot create it', async ({ workspace, xcodebuild }) => {
    const { run, runs, path, launches } = xcodebuild([{ missing: true, status: 65 }]);
    workspace.write({ 'Prior.xcresult/summary.json': Formatter.formatJson({ testFailures: [crash] }) });

    await expect(run(['-resultBundlePath', 'Prior.xcresult'], { results: [] })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 65 } }] });
    expect(runs()).toStrictEqual([[]]);
    expect(launches().map(({ action }) => action)).toStrictEqual(['test-without-building']);
    expect(readFileSync(path('Prior.xcresult/summary.json'), 'utf-8')).toContain(crash.testIdentifierString);
});

it.for([
    { source: 'one assertion', failures: assertion.failures },
    { source: 'an assertion quoting a crash', failures: [{ ...crash, failureText: 'Crash: SIGABRT' }] },
    { source: 'two assertions with the same message', failures: [assertionFailure, { ...crash, failureText: assertionFailure.failureText }] },
])('keeps $source in a single attempt without discovering tests', async ({ failures }, { xcodebuild }) => {
    const { run, runs, launches, path } = xcodebuild([{ ...assertion, failures }]);

    await expect(run()).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 65 } }] });
    expect(runs()).toStrictEqual([[]]);
    expect(launches().map(({ action }) => action)).toStrictEqual(['test-without-building', 'summary']);
    expect(readFileSync(path(`${results}/1.xcresult/assertion.txt`), 'utf-8')).toBe('receiver state at failure');
});

it('counts time waiting for test products against the run budget before spawning Xcode', async ({ xcodebuild }) => {
    const { run, runs, path } = xcodebuild([{}]);
    const products = 'Kit.xctestproducts';
    const lock = new FileLock(path(`${products}.lock`));

    expect(lock.tryLock()).toBe(true);

    try {
        await expect(run(['-testProductsPath', products], { timeLimit: 0.2 })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'TimedOut' } }] });
        expect(runs()).toStrictEqual([]);
    } finally {
        lock.unlock();
    }
});
