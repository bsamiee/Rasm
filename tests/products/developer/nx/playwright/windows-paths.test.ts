import plugin from '@rasm/nx-playwright';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Schema } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/playwright-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { place: 'in the folders the config states', options: {} },
    { place: 'under outputPath', options: { outputPath: '.artifacts/playwright/{projectName}' } },
])('keeps forward slashes in the paths Nx and Playwright receive for reports $place', async ({ options }, { workspace }) => {
    const graph = await workspace
        .write({
            'tsconfig.base.json': '{}',
            'tsconfig.shared.json': '{ "extends": "./tsconfig.base.json" }',
            'tools/pw/base.js': 'module.exports = {};\n',
            'apps/e2e/package.json': '{ "name": "e2e" }',
            'apps/e2e/tsconfig.json': '{ "extends": "../../tsconfig.shared.json" }',
            'apps/e2e/playwright.config.js': "require('../../tools/pw/base.js');\nmodule.exports = { reporter: [['html', { outputFolder: '../../reports/e2e' }], ['junit']] };\n",
        })
        .graph(plugin, options);
    const { commands, cwd, env = {} } = Schema.decodeUnknownSync(Schema.Struct({ commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray), cwd: Schema.String, env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) }))(graph.nodes['e2e']?.data.targets?.['test']?.options);

    expect([Workspace.unportable(graph), [...commands.flat(), cwd, ...Record.values(env)].filter((stated) => stated.includes('\\'))]).toStrictEqual([[], []]);
});
