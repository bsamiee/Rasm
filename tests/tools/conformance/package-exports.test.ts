import { joinPathFragments } from '@nx/devkit';
import packageExportsRule from '@rasm/conformance/package-exports/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const library = { root: 'libs/library' };
const file = joinPathFragments(library.root, 'package.json');

const missingExports = (paths: readonly string[]) => paths.map((path) => ({ sourceProject: 'library', file, message: `exports names missing file ${joinPathFragments(library.root, path)}` }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('package-exports', () => {
    it('reports dangling exports, patterns and directories and accepts conditional, shorthand, and matched pattern exports', async ({ workspace }) => {
        const shorthand = { root: 'libs/shorthand' };
        const violations = await runRule(workspace, packageExportsRule, undefined, {
            projects: { library, shorthand },
            files: {
                [file]: { exports: { './zeta': './zeta.ts', './styles/*': './css/*.css', './icons/*': './icons/*/icon.svg', './private': null, './client': { types: './client.d.ts', default: ['./client.js', './browser.js'] } } },
                [joinPathFragments(library.root, 'zeta.ts/marker')]: '',
                [joinPathFragments(library.root, 'css/print.txt')]: '',
                [joinPathFragments(library.root, 'icons/nested/close/icon.svg')]: '',
                [joinPathFragments(library.root, 'client.d.ts')]: '',
                [joinPathFragments(library.root, 'browser.js')]: '',
                [joinPathFragments(shorthand.root, 'package.json')]: { exports: './entry.js' },
                [joinPathFragments(shorthand.root, 'entry.js')]: '',
            },
        });

        expect(violations).toStrictEqual(missingExports(['zeta.ts', 'css/*.css', 'client.js']));
    });

    it('accepts files produced by targets and reports missing files their output globs exclude', async ({ workspace }) => {
        const violations = await runRule(workspace, packageExportsRule, undefined, {
            projects: { library: { ...library, targets: { build: { outputs: ['{projectRoot}/dist/**/*.js', '!{projectRoot}/dist/excluded.js'] } } } },
            files: { [file]: { exports: { '.': './dist/nested/entry.js', './chunks/*': './dist/chunks/*.js', './maps/*': './dist/*.map', './excluded': './dist/excluded.js', './types': './dist/client.d.ts' } } },
        });

        expect(violations).toStrictEqual(missingExports(['dist/*.map', 'dist/excluded.js', 'dist/client.d.ts']));
    });
});
