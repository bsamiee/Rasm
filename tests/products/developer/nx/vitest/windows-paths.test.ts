import plugin from '@rasm/nx-vitest';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { installVitest } from '#/install-vitest';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installVitest(workspace);
});

describe('@rasm/nx-vitest under Windows path separators', () => {
    it('hands Nx posix roots, inputs, and outputs for listed, nested, and parent-relative paths', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{"name":"repo","type":"module","workspaces":["packages/*","libs/*/*"]}',
                'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'libs/deep/c/package.json': '{"name":"c","type":"module"}',
                'libs/deep/c/vitest.config.ts': "export default { test: { setupFiles: ['../../../tools/vitest/setup.mts'] } };\n",
                'tools/vitest/setup.mts': '',
                'tools/vitest/tsconfig.json': '{"extends":"../../tsconfig.shared.json"}',
                'tsconfig.shared.json': '{"compilerOptions":{}}',
            })
            .graph(plugin, { outputPath: '.artifacts/vitest/{projectName}' });

        expect(Record.fromEntries(Record.values(graph.nodes).flatMap(({ name, data }) => (data.targets?.['test'] === undefined ? [] : [[name, data.root]])))).toStrictEqual({ a: 'packages/a', b: 'packages/b', c: 'libs/deep/c' });
        expect(graph.nodes['c']?.data.targets?.['test']?.inputs).toContainEqual({ json: '{workspaceRoot}/tsconfig.shared.json', fields: ['compilerOptions'] });
        expect(Workspace.unportable(graph)).toStrictEqual([]);
    });
});
