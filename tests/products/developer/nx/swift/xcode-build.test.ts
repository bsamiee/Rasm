import { existsSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runSwift } from '@rasm/nx-swift/executors/run';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend('graph', { scope: 'file' }, ({ fileWorkspace }) =>
    Fixture.modular(
        fileWorkspace,
        Record.filter(Fixture.PACKAGES, (_, at) => at.startsWith('packages/signer/')),
    ).graph(swiftPlugin, { outputPath: 'dist' }),
);

describe('live SwiftPM build and workspace scheme test execution', () => {
    test('writes each declared output of build where swift build puts the product, omitting any no-op check target on a pure Swift package', async ({ graph, fileWorkspace }) => {
        const before = fileWorkspace.files('tmp', 'packages/signer/.build');

        const { success } = await fileWorkspace.execute(runSwift, { graph, project: 'Signer', target: 'build' });

        const declared = Workspace.outputs({ graph, project: 'Signer', target: 'build' });

        expect({
            success,
            declared: declared.length,
            missing: declared.filter((output) => !existsSync(join(fileWorkspace.root, output))),
            files: fileWorkspace.files('tmp', 'packages/signer/.build'),
            hasCheck: 'check' in (graph.nodes['Signer']?.data.targets ?? {}),
        }).toStrictEqual({ success: true, declared: 1, missing: [], files: before, hasCheck: false });
    });

    test('passes every test the scheme lists through the run executor', async ({ graph, fileWorkspace }) => {
        vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));

        const { success } = await fileWorkspace.execute(runSwift, { graph, project: 'Fixture-Package', target: 'test' });

        expect(success).toBe(true);
    });
});
