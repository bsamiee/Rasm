import { existsSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { runSwift } from '@rasm/nx-swift/executors/run';
import * as Testing from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { INSTALLED, PACKAGES, XCODE } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNER = Record.filter(PACKAGES, (_, at) => at.startsWith('packages/signer/'));
const WORKSPACE_FILES = { ...Record.filter(PACKAGES, (_, at) => !at.startsWith('packages/') && !at.startsWith('x;')), ...SIGNER, ...XCODE };

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = Testing.it.extend('graph', { scope: 'file' }, ({ fileWorkspace }) =>
    fileWorkspace
        .install(...INSTALLED)
        .write(WORKSPACE_FILES)
        .graph(swiftPlugin, { outputPath: 'dist' }),
);

describe('live SwiftPM build and workspace scheme test execution', () => {
    it('writes each declared output of build where swift build puts the product, omitting any no-op check target on a pure Swift package', async ({ graph, fileWorkspace: workspace }) => {
        const before = workspace.files('tmp', 'packages/signer/.build');

        const { success } = await workspace.execute(runSwift, { graph, project: 'Signer', target: 'build' });

        const declared = Workspace.outputs({ graph, project: 'Signer', target: 'build' });

        expect({
            success,
            declared: declared.length,
            missing: declared.filter((output) => !existsSync(join(workspace.root, output))),
            files: workspace.files('tmp', 'packages/signer/.build'),
            hasCheck: 'check' in (graph.nodes['Signer']?.data.targets ?? {}),
        }).toStrictEqual({ success: true, declared: 1, missing: [], files: before, hasCheck: false });
    });

    it('passes every test the scheme lists through the run executor', async ({ graph, fileWorkspace: workspace }) => {
        vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(workspace.root, '.config'));

        const { success } = await workspace.execute(runSwift, { graph, project: 'Fixture-Package', target: 'test' });

        expect(success).toBe(true);
    });
});
