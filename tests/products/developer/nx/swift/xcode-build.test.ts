import { existsSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/swift-workspace';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend('graph', { scope: 'file' }, ({ fileWorkspace }) =>
    Fixture.modular(
        fileWorkspace,
        Record.filter(Fixture.PACKAGES, (_, at) => at.startsWith('packages/signer/')),
    ).graph(swiftPlugin, { outputPath: 'dist' }),
);

describe('live SwiftPM build and workspace scheme test execution', () => {
    test('writes each declared output of build where swift build puts the product, checking a pure Swift package by that build', async ({ graph, fileWorkspace }) => {
        const { runs } = await fileWorkspace.targetOptions(run.options, { graph, project: 'Signer', target: 'build' });
        const written = runs.flat().filter((_, index, words) => ['--scratch-path', '--build-cache-path'].includes(words[index - 1] ?? ''));
        const sources = () => fileWorkspace.files('tmp', ...written);
        const before = sources();

        const { success } = await fileWorkspace.execute(run, { graph, project: 'Signer', target: 'build' });

        const declared = Workspace.outputs({ graph, project: 'Signer', target: 'build' });

        expect({ success, declared: declared.length, missing: declared.filter((output) => !existsSync(join(fileWorkspace.root, output))), files: sources(), check: { cache: graph.nodes['Signer']?.data.targets?.['check']?.cache, dependsOn: graph.nodes['Signer']?.data.targets?.['check']?.dependsOn } }).toStrictEqual({
            success: true,
            declared: 1,
            missing: [],
            files: before,
            check: { cache: true, dependsOn: ['build'] },
        });
    });

    test('runs the built tests even when the workspace changes after compilation', async ({ graph, fileWorkspace }) => {
        vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));

        const project = 'Fixture-Package';
        const build = await fileWorkspace.execute(run, { graph, project, target: 'build' });

        expect(build.success).toBe(true);

        fileWorkspace.write({ 'Fixture.xcworkspace/contents.xcworkspacedata': null, 'Fixture.xcworkspace/xcshareddata/xcschemes/Fixture-Package.xcscheme': null });

        const result = await fileWorkspace.execute(run, { graph, project, target: 'test' });

        expect(result.success).toBe(true);
    });
});
