import { existsSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { execute as runExecutor } from '@rasm/nx-swift/executors/run';
import { it as nx, outputs } from '@rasm/testing/nx';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { INSTALLED, PACKAGES, XCODE } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNER = Record.filter(PACKAGES, (_, at) => at.startsWith('packages/signer/'));
const WORKSPACE_FILES = { ...Record.filter(PACKAGES, (_, at) => !at.startsWith('packages/') && !at.startsWith('x;')), ...SIGNER, ...XCODE };

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = nx.extend('ready', { scope: 'file' }, async ({ fileWorkspace }) => {
    const graph = await fileWorkspace
        .install(...INSTALLED)
        .write(WORKSPACE_FILES)
        .graph(swiftPlugin, { outputPath: 'dist' });
    return { root: fileWorkspace.root, graph, workspace: fileWorkspace };
});

describe('live SwiftPM build and workspace scheme test execution', () => {
    it('writes each declared output of build where swift build puts the product, omitting any no-op check target on a pure Swift package', async ({ ready: { graph, workspace } }) => {
        const before = workspace.files('tmp', 'packages/signer/.build');

        const { success } = await workspace.execute(runExecutor, graph, 'Signer', 'build');

        const declared = outputs(graph, 'Signer', 'build');

        expect({
            success,
            declared: declared.length,
            missing: declared.filter((output) => !existsSync(join(workspace.root, output))),
            files: workspace.files('tmp', 'packages/signer/.build'),
            hasCheck: 'check' in (graph.nodes['Signer']?.data.targets ?? {}),
        }).toStrictEqual({ success: true, declared: 1, missing: [], files: before, hasCheck: false });
    });

    it('passes every test the scheme lists through the run executor', async ({ ready: { root, graph, workspace }, onTestFinished }) => {
        vi.stubEnv('CFFIXED_USER_HOME', root);
        vi.stubEnv('XDG_CONFIG_HOME', join(root, '.config'));
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const { success } = await workspace.execute(runExecutor, graph, 'Fixture-Package', 'test');

        expect(success).toBe(true);
    });
});
