import plugin from '@rasm/nx-vitest';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/vitest-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [TESTS] ---------------------------------------------------------------------------

test('keeps forward slashes in the roots, inputs, and outputs Nx receives for listed, nested, and parent-relative paths', async ({ workspace }) => {
    const graph = await workspace
        .write({
            'package.json': '{ "name": "repo", "type": "module", "workspaces": ["packages/*", "libs/*/*"] }',
            'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
            'packages/a/package.json': '{ "name": "a", "type": "module" }',
            'packages/b/package.json': '{ "name": "b", "type": "module" }',
            'libs/deep/c/package.json': '{ "name": "c", "type": "module" }',
            'libs/deep/c/vitest.config.ts': "export default { test: { setupFiles: ['../../../tools/vitest/setup.mts'] } };\n",
            'tools/vitest/setup.mts': '',
            'tools/vitest/tsconfig.json': '{ "extends": "../../tsconfig.shared.json" }',
            'tsconfig.shared.json': '{ "compilerOptions": {} }',
        })
        .graph(plugin, { outputPath: '.artifacts/vitest/{projectName}' });

    expect([
        Record.map(
            Record.filter(graph.nodes, ({ data }) => 'test' in (data.targets ?? {})),
            ({ data }) => data.root,
        ),
        graph.nodes['c']?.data.targets?.['test']?.inputs,
        Workspace.unportable(graph),
    ]).toStrictEqual([{ a: 'packages/a', b: 'packages/b', c: 'libs/deep/c' }, expect.arrayContaining([{ json: '{workspaceRoot}/tsconfig.shared.json', fields: ['compilerOptions'], excludeFields: ['compilerOptions.plugins'] }]), []]);
});
