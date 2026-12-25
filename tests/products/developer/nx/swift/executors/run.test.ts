import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Effect } from 'effect';
import { expect } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

test('hands SwiftLint the compiler invocations of every build so far, a failed one included, and extra arguments to xcodebuild alone', async ({ workspace }) => {
    const { root } = workspace;
    const compiled = (module: string) => `echo 'swiftc -module-name ${module} -c @${root}/${module}.SwiftFileList'`;
    const calls = join(root, 'calls.txt');
    const recorded = `printf '%s %s\\n' "\${0##*/}" "$*" >> '${calls}'`;
    workspace.write({ 'One.swift': '', 'Two.swift': '', 'One.SwiftFileList': `${root}/One.swift\n`, 'Two.SwiftFileList': `${root}/Two.swift\n` }).commands({ xcodebuild: `${recorded}\ncase "$1" in failing) ${compiled('One')}; exit 65 ;; *) ${compiled('Two')} ;; esac`, swiftlint: `${recorded}\ncat "$2"` });
    const check = (action: string, words: readonly string[]) =>
        workspace.capture(() =>
            run(
                { runs: [['xcodebuild', action]], checks: [['swiftlint', 'analyze', 'Logs/Debug.log', 'One.swift', 'Two.swift']], log: 'Logs/Debug.log', record: { folders: [] }, __unparsed__: words },
                workspace.context({ graph: { nodes: { Kit: { name: 'Kit', type: 'lib', data: { root: '.' } } }, dependencies: {} }, project: 'Kit', target: 'check' }),
            ),
        );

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

    await expect(run({ runs: [], checks: [['sh', '-c', `(sleep 1; touch '${late}') & wait`]], within: 0.2 }, workspace.context({ graph: { nodes: { Kit: { name: 'Kit', type: 'lib', data: { root: '.' } } }, dependencies: {} }, project: 'Kit', target: 'test-host' }))).rejects.toThrow(/timed out/v);

    await Effect.runPromise(Effect.sleep('1500 millis'));

    expect(existsSync(late)).toBe(false);
});
