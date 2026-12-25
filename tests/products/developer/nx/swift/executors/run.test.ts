import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema, Struct } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSummary = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct(Struct.Record(['passedTests', 'totalTestCount'], Schema.Int))));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend('graph', { scope: 'file' }, ({ fileWorkspace, xcode, swiftpm }) =>
    fileWorkspace.write({ ...xcode, ...swiftpm({ 'packages/cli/Package.swift': 'let package = Package(name: "Cli", targets: [.executableTarget(name: "Cli")])\n' }), 'packages/cli/Sources/Cli/main.swift': 'print("cli")\n' }).graph(swiftPlugin, { outputPath: 'dist' }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it('writes each declared output of a build where swift build puts the product, writing nothing else in the workspace', async ({ graph, fileWorkspace }) => {
    const { runs } = await fileWorkspace.targetOptions(run.options, { graph, project: 'Cli', target: 'build' });
    const written = runs.flat().filter((_, index, words) => words[index - 1] === '--scratch-path');
    const before = fileWorkspace.files('tmp', ...written);

    const { success } = await fileWorkspace.execute(run, { graph, project: 'Cli', target: 'build' });
    const declared = Workspace.outputs({ graph, project: 'Cli', target: 'build' });

    expect({ success, written: declared.filter((output) => existsSync(join(fileWorkspace.root, output))).map((output) => basename(output)), files: fileWorkspace.files('tmp', ...written) }).toStrictEqual({ success: true, written: ['Cli'], files: before });
});

it('runs each test of a package directly through its workspace scheme', async ({ graph, fileWorkspace }) => {
    vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
    vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));
    const { results: [bundle = ''] = [] } = await fileWorkspace.targetOptions(run.options, { graph, project: 'Fixture-Package', target: 'test' });

    const { success } = await fileWorkspace.execute(run, { graph, project: 'Fixture-Package', target: 'test' });

    const summary = decodeSummary(execFileSync(...fileWorkspace.spawned('xcrun', ['xcresulttool', 'get', 'test-results', 'summary', '--path', join(fileWorkspace.root, bundle), '--compact'], { encoding: 'utf-8' })));

    expect({ success, ...summary }).toStrictEqual({ success: true, passedTests: 1, totalTestCount: 1 });
});

test('hands SwiftLint the compiler invocations of every build so far, a failed one included, and extra arguments to xcodebuild alone', async ({ workspace }) => {
    const { root } = workspace;
    const compiled = (module: string) => `echo 'swiftc -module-name ${module} -c @${root}/${module}.SwiftFileList'`;
    const calls = join(root, 'calls.txt');
    const recorded = `printf '%s %s\\n' "\${0##*/}" "$*" >> '${calls}'`;
    workspace.write({ 'One.swift': '', 'Two.swift': '', 'One.SwiftFileList': `${root}/One.swift\n`, 'Two.SwiftFileList': `${root}/Two.swift\n` }).commands({ xcodebuild: `${recorded}\ncase "$1" in failing) ${compiled('One')}; exit 65 ;; *) ${compiled('Two')} ;; esac`, swiftlint: `${recorded}\ncat "$2"` });
    const check = (action: string, words: readonly string[]) =>
        run(
            { runs: [['xcodebuild', action]], checks: [['swiftlint', 'analyze', 'Logs/Debug.log', 'One.swift', 'Two.swift']], log: 'Logs/Debug.log', record: { folders: [] }, __unparsed__: words },
            workspace.context({ graph: { nodes: { Kit: { name: 'Kit', type: 'lib', data: { root: '.' } } }, dependencies: {} }, project: 'Kit', target: 'check' }),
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
