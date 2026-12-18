import plugin from '@rasm/nx-playwright';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { PlaywrightFixture } from '#/playwright-workspace';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [MODELS] --------------------------------------------------------------------------

const Planned = Schema.Struct({ command: Schema.String, cwd: Schema.String, env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    PlaywrightFixture.install(workspace).write({
        'tsconfig.base.json': '{}',
        'tsconfig.shared.json': '{"extends":"./tsconfig.base.json"}',
        'tools/pw/base.js': 'module.exports = {};\n',
        'apps/e2e/package.json': '{"name":"e2e"}',
        'apps/e2e/tsconfig.json': '{"extends":"../../tsconfig.shared.json"}',
        'apps/e2e/playwright.config.js': "require('../../tools/pw/base.js');\nmodule.exports = { reporter: [['html', { outputFolder: '../../reports/e2e' }], ['junit']] };\n",
    });
});

describe('@rasm/nx-playwright under Windows path separators', () => {
    it.for([
        { case: 'in the folders the config states', options: {} },
        { case: 'under outputPath', options: { outputPath: '.artifacts/playwright/{projectName}' } },
    ])('hands Nx and Playwright posix paths for outputs $case', async ({ options }, { workspace }) => {
        const graph = await workspace.graph(plugin, options);
        const { command, cwd, env = {} } = Schema.decodeUnknownSync(Planned)(graph.nodes['e2e']?.data.targets?.['test']?.options);

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect([command, cwd, ...Record.values(env)].filter((stated) => stated.includes('\\'))).toStrictEqual([]);
    });
});
