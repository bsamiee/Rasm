import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Array, Effect, Formatter, Function, Record } from 'effect';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const KIT = { graph: { nodes: { Kit: { name: 'Kit', type: 'lib', data: { root: '.' } } }, dependencies: {} }, project: 'Kit' } satisfies Omit<Parameters<Workspace['context']>[0], 'target'>;

const it = test.extend('xcodebuild', ({ workspace }) =>
    (tests: Readonly<Record<string, number | 'abandoned' | 'cancelled' | 'fails' | 'passes' | 'silent' | 'slow' | 'unseen'>>, timeLimit?: number) => {
        const path = (name: string) => join(workspace.root, name);
        const read = (name: string) => (existsSync(path(name)) ? readFileSync(path(name), 'utf-8').trim().split('\n') : []);
        workspace
            .write({
                tests: Record.toEntries(tests)
                    .map(([identifier, outcome]) => `${outcome} ${identifier}\n`)
                    .join(''),
                'listed.json': Formatter.formatJson({ errors: [], values: [{ testPlan: 'Kit', enabledTests: Array.dedupe(Record.keys(tests).map((identifier) => identifier.replace(/\/.*/v, ''))).map((identifier) => ({ identifier })), disabledTests: [] }] }),
            })
            .commands({
                xcodebuild: `
say() { printf '\\342\\227\\207  %s\\n' "$*"; }
drop() { grep -vxF "$outcome $identifier" "$left" > "$left.next"; mv "$left.next" "$left"; }
for word; do
    case "$before" in -resultBundlePath) bundle=$word ;; -parallel-testing-enabled) alone=$word ;; -test-enumeration-output-path) exec cp '${path('listed.json')}' "$word" ;; esac
    before=$word
done
mkdir "$bundle" || exit 64
echo run >> '${path('runs')}'
left=$bundle/left
while read -r outcome identifier; do
    case " $* " in *" -skip-testing:$identifier "* | *" -skip-testing:\${identifier%/*} "*) ;; *) echo "$outcome $identifier" ;; esac
done < '${path('tests')}' > "$left"
status=0
if grep -q '^silent ' "$left"; then say() { :; }; fi
while :; do
    ended=
    say 'Test run started.'
    [ -n "$alone" ] || while read -r outcome identifier; do [ "$outcome" = unseen ] || say "Test \${identifier##*/} started."; done < "$left"
    while read -r outcome identifier; do
        name=\${identifier##*/} suite=\${identifier%/*} suite=\${suite##*/}
        [ -z "$alone" ] || { say "Suite $suite started."; [ "$outcome" = unseen ] || say "Test $name started."; }
        printf %s "$late"
        late=
        case "$outcome" in
        [0-9]* | abandoned | silent | unseen)
            echo "$identifier" >> '${path('ended')}'
            echo "$identifier" >> "$bundle/ended"
            [ "$outcome" != abandoned ] || [ "$(grep -cxF "$identifier" "$bundle/ended")" -lt 3 ] || { echo 'Testing failed: Run test suite encountered an error (Exceeded max restart count of 2.)'; exit 65; }
            [ "$outcome" = abandoned ] || [ "$outcome" = silent ] || [ "$outcome" = unseen ] || [ "$(grep -cxF "$identifier" '${path('ended')}')" -lt "$outcome" ] || drop
            ended=1
            break ;;
        cancelled) say "Test $name was cancelled after 0.016 seconds: \\"The model is not on this machine\\"" ;;
        fails) status=65; say "Test $name failed after 0.001 seconds with 1 issue." ;;
        *)
            [ "$outcome" != slow ] || sleep 1
            say "Test case passing 1 argument value to $name started."
            printf 'half a line'
            say "Test $name with 2 test cases passed after 0.001 seconds."
            echo "$identifier" >> "$bundle/passed" ;;
        esac
        [ -z "$alone" ] || say "Suite $suite passed after 0.002 seconds."
        drop
    done < "$left"
    [ -n "$ended" ] || break
    late='
Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.

'
    sleep 0.2
done
say 'Test run with 3 tests in 2 suites passed after 0.003 seconds.'
exit $status`,
            });
        const run = () =>
            workspace
                .capture(() => runExecutor({ commands: [], checks: [['xcodebuild', 'test-without-building']], results: ['results/Kit.xcresult'], ...(timeLimit !== undefined && { timeLimit }) }, workspace.context({ ...KIT, target: 'test' })))
                .then(Function.constant(['succeeded']))
                .catch((error: unknown) => [...globalThis.String(error).matchAll(/exited \d+|timed out|(?<=findings ).+(?=\)$)/gmv)].map(([told]) => told));
        return { run, passed: () => read('results/Kit.xcresult/passed'), counts: () => ({ runs: read('runs').length, ends: read('ended').length }) };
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

describe('tests that end their process', () => {
    it.for([
        {
            case: 'one Xcode starts again and again, beside one of its name in another suite',
            tests: { 'KitTests/Kit/one()': 'passes', 'KitTests/Kit/off()': 'cancelled', 'KitTests/Loops/ends(_:)': 99, 'KitTests/Kit/ends(_:)': 'passes', 'KitTests/Loops/two(_:)': 'passes' },
            told: ['Loops/ends(_:)'],
            kept: ['KitTests/Kit/one()', 'KitTests/Kit/ends(_:)', 'KitTests/Loops/two(_:)'],
            runs: 3,
        },
        { case: 'two Xcode starts again and again', tests: { 'KitTests/Loops/ends()': 99, 'KitTests/Kit/one()': 'passes', 'KitTests/Loops/endsToo()': 99, 'KitTests/Kit/two()': 'passes' }, told: ['Loops/ends()', 'Loops/endsToo()'], kept: ['KitTests/Kit/one()', 'KitTests/Kit/two()'], runs: 4 },
        { case: 'one Xcode gives up on, with every test after it', tests: { 'KitTests/Loops/ends()': 'abandoned', 'KitTests/Loops/one()': 'passes', 'KitTests/Kit/two()': 'passes' }, told: ['exited 65', 'Loops/ends()'], kept: ['KitTests/Loops/one()', 'KitTests/Kit/two()'], runs: 3 },
        { case: 'one Xcode leaves out without a word, as its run succeeds', tests: { 'KitTests/Loops/ends()': 1, 'KitTests/Kit/slow()': 'slow', 'KitTests/Kit/one()': 'passes' }, told: ['Loops/ends()'], kept: ['KitTests/Kit/slow()', 'KitTests/Kit/one()'], runs: 2 },
        { case: 'one Xcode leaves out beside a test that fails', tests: { 'KitTests/Loops/ends()': 1, 'KitTests/Kit/fails()': 'fails', 'KitTests/Kit/one()': 'passes' }, told: ['exited 65', 'Loops/ends()'], kept: ['KitTests/Kit/one()'], runs: 2 },
        { case: 'one that ends before Xcode prints its start, told by its suite', tests: { 'KitTests/Kit/one()': 'passes', 'KitTests/Loops/ends()': 'unseen', 'KitTests/Kit/two()': 'passes' }, told: ['Loops/'], kept: ['KitTests/Kit/one()', 'KitTests/Kit/two()'], runs: 3 },
        { case: 'one Xcode lists under another name, with the results so far', tests: { 'KitTests/Kit/one()': 'passes', 'KitTests/Loops/"Ends at once"': 99, 'KitTests/Kit/two()': 'passes' }, told: ['Loops/"Ends at once"'], kept: ['KitTests/Kit/one()'], runs: 2 },
        { case: 'one whose process prints no line of Swift Testing', tests: { 'KitTests/Loops/ends': 'silent', 'KitTests/Kit/one()': 'passes' }, told: ['no test it had started'], kept: [], runs: 2 },
        { case: 'the only one chosen', tests: { 'KitTests/Loops/ends()': 99 }, told: ['Loops/ends()'], kept: [], runs: 3 },
    ] as const)('fail their check by name, and no other test loses its result: $case', async ({ tests, told, kept, runs }, { xcodebuild }) => {
        const { run, passed, counts } = xcodebuild(tests);

        await expect(run()).resolves.toStrictEqual(told);
        expect(passed()).toStrictEqual(kept);
        expect(counts().runs).toBe(runs);
        expect(counts().ends).toBeLessThan(10 * runs);
    });

    it('are named where the other tests cannot be listed', async ({ workspace, xcodebuild }) => {
        const { run } = xcodebuild({ 'KitTests/Kit/one()': 'passes', 'KitTests/Loops/ends()': 99 });
        workspace.write({ 'listed.json': null });

        await expect(run()).resolves.toStrictEqual(['Loops/ends()', 'exited 1']);
    });

    it('take the time limit of their check once over all its runs', async ({ xcodebuild }) => {
        const { run } = xcodebuild({ 'KitTests/Kit/slow()': 'slow', 'KitTests/Loops/ends()': 99 }, 2.5);

        await expect(run()).resolves.toContain('timed out');
    });

    it('are the one reason to run a check again', async ({ xcodebuild }) => {
        const { run, passed, counts } = xcodebuild({ 'KitTests/Kit/one()': 'passes', 'KitTests/Kit/off()': 'cancelled', 'KitTests/Kit/slow()': 'slow' });

        await expect(run()).resolves.toStrictEqual(['succeeded']);
        expect(passed()).toStrictEqual(['KitTests/Kit/one()', 'KitTests/Kit/slow()']);
        expect(counts()).toStrictEqual({ runs: 1, ends: 0 });
    });
});
