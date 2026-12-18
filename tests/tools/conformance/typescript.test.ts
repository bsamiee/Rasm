import typescriptRule from '@rasm/conformance/typescript/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('typescript', () => {
    it('reports dangling exact exports and directories and accepts conditional, shorthand, and pattern exports', async ({ workspace }) => {
        const file = 'libs/library/package.json';
        const violations = await runRule(
            workspace,
            typescriptRule,
            undefined,
            {
                projects: { library: {}, shorthand: {} },
                files: {
                    [file]: { exports: { './zeta': './zeta.ts', './styles/*': './css/*.css', './private': null, './client': { types: './client.d.ts', default: ['./client.js', './browser.js'] } } },
                    'libs/library/zeta.ts/marker': '',
                    'libs/library/client.d.ts': '',
                    'libs/library/browser.js': '',
                    'libs/shorthand/package.json': { exports: './entry.js' },
                    'libs/shorthand/entry.js': '',
                },
            },
        );

        expect(violations).toStrictEqual([
            { sourceProject: 'library', file, message: 'exports names missing file libs/library/zeta.ts' },
            { sourceProject: 'library', file, message: 'exports names missing file libs/library/client.js' },
        ]);
    });

    it('accepts files produced by targets and reports missing files their output globs exclude', async ({ workspace }) => {
        const file = 'libs/library/package.json';
        const violations = await runRule(
            workspace,
            typescriptRule,
            undefined,
            { projects: { library: { targets: { build: { outputs: ['{projectRoot}/dist/**/*.js', '!{projectRoot}/dist/excluded.js'] } } } }, files: { [file]: { exports: { '.': './dist/nested/entry.js', './excluded': './dist/excluded.js', './types': './dist/client.d.ts' } } } },
        );

        expect(violations).toStrictEqual([
            { sourceProject: 'library', file, message: 'exports names missing file libs/library/dist/excluded.js' },
            { sourceProject: 'library', file, message: 'exports names missing file libs/library/dist/client.d.ts' },
        ]);
    });
});
