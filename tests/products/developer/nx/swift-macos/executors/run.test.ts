import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { basename, join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runExecutor } from '@rasm/nx-swift/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Schema, Struct } from 'effect';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSummary = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct(Struct.Record(['passedTests', 'totalTestCount'], Schema.Int))));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend('graph', { scope: 'file' }, ({ fileWorkspace, xcode, swiftpm }) =>
    fileWorkspace.write({ ...xcode, ...swiftpm({ 'packages/cli/Package.swift': 'let package = Package(name: "Cli", targets: [.executableTarget(name: "Cli")])\n' }), 'packages/cli/Sources/Cli/main.swift': 'print("cli")\n' }).graph(swiftPlugin, { outputPath: 'dist' }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it('writes each declared output of a build where swift build puts the product, writing nothing else in the workspace', async ({ graph, fileWorkspace }) => {
    const { commands } = await fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Cli', target: 'build' });
    const scratchPaths = commands.flat().filter((_, index, words) => words[index - 1] === '--scratch-path');
    const before = fileWorkspace.files('tmp', ...scratchPaths);

    const { success } = await fileWorkspace.execute(runExecutor, { graph, project: 'Cli', target: 'build' });
    const declared = Workspace.outputs({ graph, project: 'Cli', target: 'build' });

    expect({ success, written: declared.filter((output) => existsSync(join(fileWorkspace.root, output))).map((output) => basename(output)), files: fileWorkspace.files('tmp', ...scratchPaths) }).toStrictEqual({ success: true, written: ['Cli'], files: before });
});

it('runs each test of a package directly through its workspace scheme', async ({ graph, fileWorkspace }) => {
    vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
    vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));
    const { results: [bundle = ''] = [] } = await fileWorkspace.targetOptions(runExecutor.options, { graph, project: 'Fixture-Package', target: 'test' });

    const { success } = await fileWorkspace.execute(runExecutor, { graph, project: 'Fixture-Package', target: 'test' });

    const summary = decodeSummary(execFileSync(...fileWorkspace.spawned('xcrun', ['xcresulttool', 'get', 'test-results', 'summary', '--path', join(fileWorkspace.root, bundle), '--compact'], { encoding: 'utf-8' })));

    expect({ success, ...summary }).toStrictEqual({ success: true, passedTests: 1, totalTestCount: 1 });
});
