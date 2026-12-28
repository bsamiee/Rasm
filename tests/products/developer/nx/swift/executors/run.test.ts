import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { FileLock } from '@nx/devkit/internal';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Effect, Formatter, Schema } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const KIT = { graph: { nodes: { Kit: { name: 'Kit', type: 'lib', data: { root: '.' } } }, dependencies: {} }, project: 'Kit' } satisfies Omit<Parameters<Workspace['context']>[0], 'target'>;

const results = 'results/Kit';
const crashed = 'KitTests/First/Loops/ends()';
const sibling = 'KitTests/Second/Loops/ends()';
const neighbor = 'NeighborTests/First/Loops/ends()';
const crash = { targetName: 'KitTests', testIdentifierString: 'First/Loops/ends()', testIdentifierURL: 'test://com.apple.xcode/Kit/KitTests/First/Loops/ends()', failureText: 'Crash: SIGABRT' };
const details = { testIdentifier: 'First/Loops/ends()', testIdentifierURL: crash.testIdentifierURL, testResult: 'Failed' };
const interruption = { restart: true, failures: [crash], details, attachments: { 'original.ips': 'original crash payload' } };
const assertion = { failures: [{ targetName: 'NeighborTests', testIdentifierString: 'First/Loops/ends()', failureText: 'Expectation failed: received 0' }], status: 65, attachments: { 'assertion.txt': 'receiver state at failure' } };
const serial = ['-parallel-testing-enabled', 'NO'];
const unattributed = { reason: { _tag: 'Refused', findings: ['Xcode did not identify the interrupted test'] } };
const decodeRuns = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Array(Schema.Array(Schema.String))));

const it = test.extend('xcodebuild', ({ workspace }) =>
    (
        attempts: readonly { readonly failures?: readonly object[]; readonly details?: object; readonly restart?: boolean; readonly missing?: boolean; readonly status?: number; readonly attachments?: Readonly<Record<string, string>> }[],
        identifiers: readonly string[] = [crashed, sibling, neighbor],
        errors: readonly string[] = [],
    ) => {
        const path = (name: string) => join(workspace.root, name);
        workspace
            .write({
                'script.json': Formatter.formatJson({ attempts, enumeration: { errors, values: [{ enabledTests: identifiers.map((identifier) => ({ identifier })) }] } }),
                'runs.json': '[]',
                'runner.mjs': `
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const args = process.argv.slice(3);
const option = (flag) => args.find((_, index) => args[index - 1] === flag);
const { attempts, enumeration } = JSON.parse(readFileSync('script.json', 'utf-8'));
const output = option('-test-enumeration-output-path');
const run = () => {
    const runs = JSON.parse(readFileSync('runs.json', 'utf-8'));
    const { failures = [], details, restart, missing, status = 0, attachments } = attempts[runs.length] ?? { missing: true, status: 91 };
    const bundle = option('-resultBundlePath');
    writeFileSync('runs.json', JSON.stringify([...runs, args.slice(0, args.indexOf('-resultBundlePath'))]));
    restart && console.log('Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.');
    const files = { 'summary.json': JSON.stringify({ testFailures: failures }), ...(details && { 'test-details.json': JSON.stringify(details) }), ...attachments };
    missing || mkdirSync(bundle, { recursive: true });
    missing || Object.entries(files).forEach(([file, contents]) => writeFileSync(join(bundle, file), contents));
    process.exitCode = status;
};
output ? writeFileSync(output, JSON.stringify(enumeration)) : run();
`,
            })
            .commands({
                xcodebuild: `exec '${process.execPath}' '${path('runner.mjs')}' "$@"`,
                xcrun: `case "$4" in
    summary) exec cat "$6/summary.json" ;;
    test-details) printf '%s\\n' "$6" >> details.txt; exec cat "$8/test-details.json" ;;
esac`,
            });
        const run = (args: readonly string[] = [], options: { readonly timeLimit?: number; readonly __unparsed__?: readonly string[]; readonly results?: readonly string[] } = {}) =>
            workspace.capture(() => runExecutor({ commands: [], checks: [['xcodebuild', 'test-without-building', ...args]], results: [results], ...options }, workspace.context({ ...KIT, target: 'test' })));
        return { run, runs: () => decodeRuns(readFileSync(path('runs.json'), 'utf-8')), path, bundles: () => readdirSync(path(results)).toSorted() };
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
    const late = join(workspace.root, 'late');

    await expect(runExecutor({ commands: [], checks: [['sh', '-c', `(sleep 1; touch '${late}') & wait`]], timeLimit: 0.2 }, workspace.context({ ...KIT, target: 'test-host' }))).rejects.toThrow(/timed out/v);

    await Effect.runPromise(Effect.sleep('1500 millis'));

    expect(existsSync(late)).toBe(false);
});

it('retains an interrupted test and the independent assertion in a surviving suite with the same labels', async ({ xcodebuild }) => {
    const { run, runs, path } = xcodebuild([{ ...interruption, status: 65 }, assertion]);
    const plan = ['-testPlan', 'Kit', '-only-test-configuration', 'Debug'];
    const args = [...plan, '-only-testing:KitTests', '-only-testing', 'NeighborTests', '-skip-testing:Other', '-parallel-testing-enabled', 'YES', '-retry-tests-on-failure', '-test-iterations', '5', '-test-repetition-relaunch-enabled', 'YES'];

    await expect(run(args)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 65 } }, { reason: { _tag: 'Refused', findings: [crashed] } }, { reason: { _tag: 'Exited', code: 65 } }] });
    expect(runs()).toStrictEqual([args, [...plan, ...serial, `-only-testing:${sibling}`, `-only-testing:${neighbor}`]]);
    expect(readFileSync(path('details.txt'), 'utf-8').trim()).toBe(crash.testIdentifierURL);
    expect(readFileSync(path(`${results}/1.xcresult/original.ips`), 'utf-8')).toBe('original crash payload');
    expect(readFileSync(path(`${results}/2.xcresult/assertion.txt`), 'utf-8')).toBe('receiver state at failure');
});

it('uses the third attempt only for a newly attributable interruption, keeping the gap when the first bundle never appeared', async ({ xcodebuild }) => {
    const other = { ...crash, testIdentifierString: 'Second/Loops/ends()', testIdentifierURL: 'test://com.apple.xcode/Kit/KitTests/Second/Loops/ends()' };
    const { run, runs, bundles } = xcodebuild([{ restart: true, missing: true }, interruption, { restart: true, failures: [other], details: { testIdentifier: other.testIdentifierString, testIdentifierURL: other.testIdentifierURL, testResult: 'Failed' } }]);
    const args = ['-skip-testing', 'UnrelatedTests'];

    await expect(run(args)).rejects.toMatchObject({ errors: [unattributed, { reason: { _tag: 'Missing' } }, { reason: { findings: [crashed] } }, { reason: { findings: [sibling] } }] });
    expect(runs()).toStrictEqual([args, [...args, ...serial], [...args, ...serial, `-skip-testing:${crashed}`]]);
    expect(bundles()).toStrictEqual(['2.xcresult', '3.xcresult']);
});

it.for([
    { source: 'an unselected suite', attempt: interruption, identifiers: [sibling, neighbor], issues: [] },
    { source: 'duplicate selector rows', attempt: interruption, identifiers: [crashed, crashed, sibling], issues: [{ reason: { _tag: 'Ambiguous', candidates: [crashed, crashed] } }] },
    { source: 'distinct result identities', attempt: { ...interruption, failures: [crash, { ...crash, testIdentifierURL: `${crash.testIdentifierURL}/case` }] }, identifiers: [crashed, sibling], issues: [{ reason: { _tag: 'Ambiguous' } }] },
    { source: 'an argument of a selected function', attempt: { ...interruption, details: { ...details, arguments: [{ value: '1' }] } }, identifiers: [crashed, sibling], issues: [] },
    { source: 'a result belonging to another suite', attempt: { ...interruption, details: { ...details, testIdentifier: 'Second/Loops/ends()' } }, identifiers: [crashed, sibling], issues: [] },
    { source: 'an incomplete enumeration', attempt: interruption, identifiers: [crashed, sibling], errors: ['test discovery interrupted'], issues: [{ reason: { _tag: 'Refused', findings: ['test discovery interrupted'] } }] },
])('leaves a crash from $source unattributed and repeats the exact selection only once', async ({ attempt, identifiers, errors, issues }, { xcodebuild }) => {
    const { run, runs } = xcodebuild([attempt, { restart: true }], identifiers, errors);
    const args = ['-only-testing', 'KitTests', '-only-testing:NeighborTests'];

    await expect(run(args)).rejects.toMatchObject({ errors: [unattributed, ...issues, unattributed] });
    expect(runs()).toStrictEqual([args, [...args, ...serial]]);
});

it('does not spend the last attempt on a crash already excluded', async ({ xcodebuild }) => {
    const { run, runs } = xcodebuild([interruption, interruption]);

    await expect(run()).rejects.toMatchObject({ errors: [{ reason: { findings: [crashed] } }, unattributed] });
    expect(runs()).toStrictEqual([[], [...serial, `-skip-testing:${crashed}`]]);
});

it('lets the CLI narrow a whole host suite down to one test and stops when it was the only selection', async ({ xcodebuild }) => {
    const { run, runs } = xcodebuild([interruption]);
    const args = ['-only-testing', crashed];

    await expect(run(['-only-testing:KitTests'], { __unparsed__: args })).rejects.toMatchObject({ errors: [{ reason: { findings: [crashed] } }] });
    expect(runs()).toStrictEqual([args]);
});

it('keeps the initial crash bundle when recovery fails before producing a bundle', async ({ xcodebuild }) => {
    const { run, path, bundles } = xcodebuild([interruption, { missing: true, status: 70 }]);

    await expect(run()).rejects.toMatchObject({ errors: [{ reason: { findings: [crashed] } }, { reason: { _tag: 'Exited', code: 70 } }] });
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
    const { run, runs, path } = xcodebuild([{ missing: true, status: 65 }]);
    workspace.write({ 'Prior.xcresult/summary.json': Formatter.formatJson({ testFailures: [crash] }), 'Prior.xcresult/test-details.json': Formatter.formatJson(details) });

    await expect(run(['-resultBundlePath', 'Prior.xcresult'], { results: [] })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 65 } }] });
    expect(runs()).toStrictEqual([[]]);
    expect(readFileSync(path('Prior.xcresult/summary.json'), 'utf-8')).toContain(crash.testIdentifierURL);
});

it('keeps an ordinary assertion failure in a single attempt', async ({ xcodebuild }) => {
    const { run, runs, path } = xcodebuild([assertion]);

    await expect(run()).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 65 } }] });
    expect(runs()).toStrictEqual([[]]);
    expect(readFileSync(path(`${results}/1.xcresult/assertion.txt`), 'utf-8')).toBe('receiver state at failure');
});

it('counts time waiting for test products against the run budget before spawning Xcode', async ({ xcodebuild }) => {
    const { run, runs, path } = xcodebuild([{}]);
    const products = 'Kit.xctestproducts';
    const lock = new FileLock(path(`${products}.lock`));

    expect(lock.tryLock()).toBe(true);

    try {
        await expect(run(['-testProductsPath', products], { timeLimit: 0.2 })).rejects.toThrow(/timed out/v);
        expect(runs()).toStrictEqual([]);
    } finally {
        lock.unlock();
    }
});
