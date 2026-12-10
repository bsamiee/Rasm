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
    test('writes each declared output of build where swift build puts the product, emitting standalone swift build check on a pure Swift package', async ({ graph, fileWorkspace }) => {
        const before = fileWorkspace.files('tmp', 'packages/signer/.build');

        const { success } = await fileWorkspace.execute(run, { graph, project: 'Signer', target: 'build' });

        const declared = Workspace.outputs({ graph, project: 'Signer', target: 'build' });
        const checkOptions = await Workspace.targetOptions(run.options, { graph, project: 'Signer', target: 'check' });

        expect({
            success,
            declared: declared.length,
            missing: declared.filter((output) => !existsSync(join(fileWorkspace.root, output))),
            files: fileWorkspace.files('tmp', 'packages/signer/.build'),
            check: {
                cache: graph.nodes['Signer']?.data.targets?.['check']?.cache,
                runs: checkOptions.runs,
            },
        }).toStrictEqual({
            success: true,
            declared: 1,
            missing: [],
            files: before,
            check: {
                cache: true,
                runs: [['swift', 'build', '--package-path', 'packages/signer', '--force-resolved-versions', '--disable-index-store']],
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
