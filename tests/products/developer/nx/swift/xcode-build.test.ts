import { existsSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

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
        const before = fileWorkspace.files('tmp', '.cache/swiftpm/packages/signer/.build');

        const { success } = await fileWorkspace.execute(run, { graph, project: 'Signer', target: 'build' });

        const declared = Workspace.outputs({ graph, project: 'Signer', target: 'build' });

        expect({
            success,
            declared: declared.length,
            missing: declared.filter((output) => !existsSync(join(fileWorkspace.root, output))),
            linkedManifest: before.has(join('node_modules', '@rasm', 'nx-swift', 'package.json')),
            files: fileWorkspace.files('tmp', '.cache/swiftpm/packages/signer/.build'),
            check: {
                cache: graph.nodes['Signer']?.data.targets?.['check']?.cache,
                dependsOn: graph.nodes['Signer']?.data.targets?.['check']?.dependsOn,
            },
        }).toStrictEqual({
            success: true,
            declared: 1,
            missing: [],
            linkedManifest: false,
            files: before,
            check: {
                cache: true,
                dependsOn: ['build'],
            },
        });
    });

    test('passes every test the scheme lists through the run executor', async ({ graph, fileWorkspace }) => {
        vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));

        const { success } = await fileWorkspace.execute(run, { graph, project: 'Fixture-Package', target: 'test' });

        expect(success).toBe(true);
    });
});
