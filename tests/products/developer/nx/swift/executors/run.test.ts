import { existsSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend('graph', { scope: 'file' }, ({ fileWorkspace, xcode, swiftpm }) =>
    fileWorkspace.write({ ...xcode, ...swiftpm({ 'packages/cli/Package.swift': 'let package = Package(name: "Cli", targets: [.executableTarget(name: "Cli")])\n' }), 'packages/cli/Sources/Cli/main.swift': 'print("cli")\n' }).graph(swiftPlugin, { outputPath: 'dist' }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it('writes each declared output of a build where swift build puts the product, writing nothing beside its scratch and cache paths', async ({ graph, fileWorkspace }) => {
    const { runs } = await fileWorkspace.targetOptions(run.options, { graph, project: 'Cli', target: 'build' });
    const written = runs.flat().filter((_, index, words) => ['--scratch-path', '--build-cache-path'].includes(words[index - 1] ?? ''));
    const before = fileWorkspace.files('tmp', ...written);

    const { success } = await fileWorkspace.execute(run, { graph, project: 'Cli', target: 'build' });
    const declared = Workspace.outputs({ graph, project: 'Cli', target: 'build' });

    expect({ success, declared: declared.length, missing: declared.filter((output) => !existsSync(join(fileWorkspace.root, output))), files: fileWorkspace.files('tmp', ...written) }).toStrictEqual({ success: true, declared: 1, missing: [], files: before });
});

it('runs the tests of a package directly through its workspace scheme', async ({ graph, fileWorkspace }) => {
    vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
    vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));
    const tested = await fileWorkspace.execute(run, { graph, project: 'Fixture-Package', target: 'test' });

    expect(tested.success).toBe(true);
});
