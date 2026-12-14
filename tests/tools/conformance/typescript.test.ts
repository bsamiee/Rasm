import typescriptRule from '@rasm/conformance/typescript/rule';
import { describe, expect, it } from 'vitest';
import { Conformance } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = {
    libraries: ['libs/typescript'],
    names: { 'libs/typescript/web': '@rasm/web-' },
    alignedGroups: {
        effect: ['effect', '@effect/platform-*', '@effect/vitest'],
        vitest: ['vitest', '@vitest/*'],
        oxlint: ['oxlint', '@oxlint/*'],
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const checked = Conformance.report(typescriptRule, OPTIONS);
const fixed = Conformance.fix(typescriptRule, OPTIONS);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('typescript', () => {
    it('enforces manifest structure without duplicating hk prose grammar or forbidden path checks', async () => {
        const violations = await checked({
            projects: {
                root: { root: '.', projectFiles: [] },
                'bad-web': { root: 'libs/typescript/web/routing', projectFiles: [] },
                undescribed: { projectFiles: [] },
                prose: { projectFiles: [] },
            },
            files: {
                'package.json': { name: 'rasm', description: 'Workspace root', type: 'module', scripts: { prepare: 'true' } },
                'libs/typescript/web/routing/project.json': {},
                'libs/typescript/web/routing/package.json': {
                    name: '@rasm/routing',
                    description: 'A routing library.',
                    main: './dist/ok.js',
                    os: ['darwin'],
                    scripts: { build: 'tsc' },
                    dependencies: { effect: '^4.0.0' },
                },
                'libs/undescribed/package.json': { name: '@test/undescribed', type: 'module' },
                'libs/prose/package.json': { name: '@test/prose', description: 'A sentence ending with a period.', type: 'module', imports: { '#/*': './src/*.ts' } },
            },
        });

        expect(violations.filter(({ sourceProject }) => sourceProject === 'prose')).toStrictEqual([]);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'undescribed')).toStrictEqual([{ sourceProject: 'undescribed', file: 'libs/undescribed/package.json', message: 'omits package description' }]);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'bad-web')).toHaveLength(8);
    });

    it('validates closed 1:1 exports, file existence, sorting, package.json placement, ambient types, and prebuilt wasm', async () => {
        const violations = await checked({
            projects: {
                app: { projectFiles: [] },
                misplaced: { projectFiles: [] },
                shorthand: { projectFiles: [] },
                good: { root: 'libs/typescript/web/hosting', projectFiles: [] },
                plugin: { projectFiles: [] },
                wasm: { projectFiles: [] },
                'good-types': { projectFiles: [] },
                'bad-types-path': { projectFiles: [] },
                'bad-types-extra': { projectFiles: [] },
            },
            files: {
                'libs/app/package.json': { name: '@test/app', description: 'Client', type: 'module', exports: { './zeta': './zeta.ts', './client': './client.ts', './package.json': './package.json' } },
                'libs/app/client.ts/marker': '',
                'libs/app/zeta.ts': '',
                'libs/misplaced/package.json': { name: '@test/misplaced', description: 'Misplaced', type: 'module', exports: { './package.json': './package.json', './entry': './entry.ts' } },
                'libs/misplaced/entry.ts': '',
                'libs/shorthand/package.json': { name: '@test/shorthand', description: 'Shorthand', type: 'module', exports: './entry.ts' },
                'libs/shorthand/entry.ts': '',
                'libs/typescript/web/hosting/package.json': {
                    name: '@rasm/web-hosting',
                    description: 'Web hosting library',
                    type: 'module',
                    sideEffects: false,
                    exports: {
                        './button': './button.tsx',
                        './cjs': './cjs.cts',
                        './entry': './entry.mts',
                        './server': { workerd: './server/worker.ts', default: './server/node.ts' },
                        './styles.css': './styles.css',
                        './tsconfig.base.json': './tsconfig.base.json',
                        './package.json': './package.json',
                    },
                },
                'libs/typescript/web/hosting/button.tsx': '',
                'libs/typescript/web/hosting/cjs.cts': '',
                'libs/typescript/web/hosting/entry.mts': '',
                'libs/typescript/web/hosting/server/worker.ts': '',
                'libs/typescript/web/hosting/server/node.ts': '',
                'libs/typescript/web/hosting/styles.css': '',
                'libs/typescript/web/hosting/tsconfig.base.json': {},
                'libs/plugin/package.json': {
                    name: '@test/plugin',
                    description: 'Nx plugin package',
                    type: 'module',
                    executors: './executors.json',
                    generators: './generators.json',
                    exports: {
                        '.': './plugin.ts',
                        './executors.json': './executors.json',
                        './executors/*/executor': './executors/*/executor.ts',
                        './generators.json': './generators.json',
                        './generators/*/generator': './generators/*/generator.ts',
                        './package.json': './package.json',
                    },
                },
                'libs/plugin/plugin.ts': '',
                'libs/plugin/executors.json': { executors: {} },
                'libs/plugin/generators.json': { generators: {} },
                'libs/wasm/package.json': {
                    name: '@test/wasm',
                    description: 'Prebuilt wasm',
                    type: 'module',
                    exports: { '.': { types: './dist/index.d.mts', default: './dist/index.mjs' }, './dist/*.wasm': './dist/*.wasm', './package.json': './package.json' },
                },
                'libs/wasm/dist/index.d.mts': '',
                'libs/wasm/dist/index.mjs': '',
                'libs/good-types/package.json': { name: '@test/good-types', description: 'Ambient types', type: 'module', exports: { './client': { types: './client.d.ts' }, './package.json': './package.json' } },
                'libs/good-types/client.d.ts': '',
                'libs/bad-types-path/package.json': { name: '@test/bad-types-path', description: 'Bad path', type: 'module', exports: { './client': { types: './other.d.ts' }, './package.json': './package.json' } },
                'libs/bad-types-path/other.d.ts': '',
                'libs/bad-types-extra/package.json': { name: '@test/bad-types-extra', description: 'Extra key', type: 'module', exports: { './client': { types: './client.d.ts', default: './client.ts' }, './package.json': './package.json' } },
                'libs/bad-types-extra/client.d.ts': '',
                'libs/bad-types-extra/client.ts': '',
            },
        });

        expect(violations).toStrictEqual(
            expect.arrayContaining([
                { sourceProject: 'app', file: 'libs/app/package.json', message: 'exports names missing file libs/app/client.ts' },
                { sourceProject: 'app', file: 'libs/app/package.json', message: 'exports keys must be sorted alphabetically' },
                { sourceProject: 'misplaced', file: 'libs/misplaced/package.json', message: 'exports must place "./package.json" last' },
                { sourceProject: 'shorthand', file: 'libs/shorthand/package.json', message: 'exports must expose "./package.json": "./package.json"' },
                { sourceProject: 'bad-types-path', file: 'libs/bad-types-path/package.json', message: 'export "./client" violates closed 1:1 exports' },
                { sourceProject: 'bad-types-extra', file: 'libs/bad-types-extra/package.json', message: 'export "./client" violates closed 1:1 exports' },
            ]),
        );
        expect(violations).toHaveLength(6);
    });

    it('verifies package.json files covers every export target on publishable packages', async () => {
        const violations = await checked({
            projects: {
                good: { projectFiles: [] },
                'no-files': { projectFiles: [] },
                uncovered: { projectFiles: [] },
                'private-pkg': { projectFiles: [] },
            },
            files: {
                'libs/good/package.json': {
                    name: '@test/good',
                    version: '0.1.0',
                    description: 'Published package with complete files',
                    type: 'module',
                    files: ['dist/**/*.js', 'dist/**/*.d.ts', 'styles/*.css'],
                    exports: { './entry': './entry.ts', './styles/base.css': './styles/base.css', './package.json': './package.json' },
                },
                'libs/good/entry.ts': '',
                'libs/good/styles/base.css': '',
                'libs/no-files/package.json': {
                    name: '@test/no-files',
                    version: '0.1.0',
                    description: 'Published package missing files field',
                    type: 'module',
                    exports: { './entry': './entry.ts', './package.json': './package.json' },
                },
                'libs/no-files/entry.ts': '',
                'libs/uncovered/package.json': {
                    name: '@test/uncovered',
                    version: '0.1.0',
                    description: 'Published package omitting CSS from files',
                    type: 'module',
                    files: ['dist/**/*.js'],
                    exports: { './entry': './entry.ts', './styles/base.css': './styles/base.css', './package.json': './package.json' },
                },
                'libs/uncovered/entry.ts': '',
                'libs/uncovered/styles/base.css': '',
                'libs/private-pkg/package.json': {
                    name: '@test/private-pkg',
                    version: '0.1.0',
                    private: true,
                    description: 'Private package without files',
                    type: 'module',
                    exports: { './entry': './entry.ts', './package.json': './package.json' },
                },
                'libs/private-pkg/entry.ts': '',
            },
        });

        expect(violations).toStrictEqual([
            { sourceProject: 'no-files', file: 'libs/no-files/package.json', message: 'publishable package must declare files covering exports' },
            { sourceProject: 'uncovered', file: 'libs/uncovered/package.json', message: 'publishable package files omits export target ./styles/base.css' },
        ]);
    });

    it('verifies catalog: specifiers exist in pnpm-workspace.yaml and aligned catalog groups share one version', async () => {
        const violations = await checked({
            projects: { lib: { projectFiles: [] } },
            files: {
                'pnpm-workspace.yaml': ['catalog:', '  effect: 4.2.1', '  "@effect/platform-node": 4.2.0', '  vitest: 5.2.0', '  "@vitest/ui": 5.2.0', '  oxlint: 1.97.0', '  "@oxlint/plugins": 1.96.0', 'catalogs:', '  peers:', '    effect: ^4.2.1'].join('\n'),
                'libs/lib/package.json': {
                    name: '@test/lib',
                    description: 'Catalog consumer',
                    type: 'module',
                    dependencies: { effect: 'catalog:', ghost: 'catalog:' },
                    peerDependencies: { effect: 'catalog:peers', missingPeer: 'catalog:peers' },
                },
            },
        });

        expect(violations).toHaveLength(4);
        expect(violations.map(({ file }) => file)).toStrictEqual(['pnpm-workspace.yaml', 'pnpm-workspace.yaml', 'libs/lib/package.json', 'libs/lib/package.json']);
        expect(violations.some(({ message }) => message.includes('aligned catalog group "effect"'))).toBe(true);
        expect(violations.some(({ message }) => message.includes('aligned catalog group "oxlint"'))).toBe(true);
        expect(violations).toContainEqual({ sourceProject: 'lib', file: 'libs/lib/package.json', message: 'dependencies.ghost references missing catalog: entry in pnpm-workspace.yaml' });
        expect(violations).toContainEqual({ sourceProject: 'lib', file: 'libs/lib/package.json', message: 'peerDependencies.missingPeer references missing catalog:peers entry in pnpm-workspace.yaml' });
    });

    it('validates tsconfig parsing, exclude invariants, outDir/package.json deduplication, and runtime include retention', async () => {
        const violations = await checked({
            projects: {
                bad: { projectFiles: [] },
                defaults: { projectFiles: [] },
                'omit-out': { projectFiles: [] },
                'empty-exclude': { projectFiles: [] },
                solution: { projectFiles: [] },
                'no-emit': { projectFiles: [] },
                'out-pkg': { projectFiles: [] },
                'root-out': { projectFiles: [] },
                browser: { projectFiles: [] },
            },
            files: {
                'tsconfig.base.json': { compilerOptions: { composite: true, module: 'nodenext', verbatimModuleSyntax: true, outDir: '${configDir}/dist' } },
                'libs/bad/tsconfig.json': '{ invalid json',
                'libs/bad/package.json': '{ invalid json',
                'libs/defaults/tsconfig.json': { extends: '../../tsconfig.base.json', exclude: ['node_modules', 'dist/**'] },
                'libs/omit-out/tsconfig.json': { extends: '../../tsconfig.base.json', exclude: ['**/*.node.ts'] },
                'libs/omit-out/tsconfig.valid.json': { extends: '../../tsconfig.base.json', exclude: ['${configDir}/dist', '**/*.node.ts'] },
                'libs/empty-exclude/tsconfig.json': { extends: '../../tsconfig.base.json', exclude: [] },
                'libs/solution/tsconfig.json': { files: [], references: [{ path: './tsconfig.lib.json' }], exclude: ['**/*.test.ts'] },
                'libs/solution/tsconfig.lib.json': { extends: '../../tsconfig.base.json' },
                'libs/no-emit/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { noEmit: true }, exclude: ['*.workers.test.ts'] },
                'libs/out-pkg/tsconfig.json': { extends: '../../tsconfig.base.json' },
                'libs/out-pkg/tsconfig.node.json': { extends: '../../tsconfig.base.json' },
                'libs/out-pkg/dist/package.json': {},
                'libs/root-out/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { outDir: '.' } },
                'libs/root-out/package.json': { name: '@test/root-out', description: 'Root outDir', type: 'module' },
                'libs/browser/tsconfig.browser.json': { extends: '../../tsconfig.base.json', include: ['**/*.browser.ts'] },
                'libs/browser/main.browser.ts': 'export const platform = "browser";',
            },
        });

        expect(violations.filter(({ sourceProject }) => sourceProject === 'out-pkg')).toStrictEqual([{ sourceProject: 'out-pkg', file: 'libs/out-pkg/dist/package.json', message: 'sits in an outDir, where it breaks Node ESM package resolution' }]);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'browser')).toStrictEqual([]);
        expect(violations.map(({ sourceProject, file }) => [sourceProject, file])).toStrictEqual(
            expect.arrayContaining([
                ['bad', 'libs/bad/tsconfig.json'],
                ['bad', 'libs/bad/package.json'],
                ['defaults', 'libs/defaults/tsconfig.json'],
                ['omit-out', 'libs/omit-out/tsconfig.json'],
                ['empty-exclude', 'libs/empty-exclude/tsconfig.json'],
            ]),
        );
        expect(violations).toHaveLength(6);
    });

    it('derives tsconfig defaults dynamically, preserves base overrides, and enforces @types/node parity', async () => {
        const violations = await checked({
            projects: {
                'bad-ts': { projectFiles: [] },
                'no-base': { projectFiles: [] },
                'missing-node': { projectFiles: [] },
                'override-default': { projectFiles: [] },
                'legacy-target': { projectFiles: [] },
                codegen: { projectFiles: [] },
            },
            files: {
                'tsconfig.base.json': { compilerOptions: { composite: true, module: 'nodenext', verbatimModuleSyntax: true } },
                'tsconfig.allow-js.json': { extends: './tsconfig.base.json', compilerOptions: { allowJs: true } },
                'libs/bad-ts/package.json': { name: '@test/bad-ts', description: 'Valid package', type: 'module', devDependencies: { '@types/node': 'catalog:' } },
                'libs/bad-ts/tsconfig.json': {
                    extends: '../../tsconfig.base.json',
                    compilerOptions: { composite: false, incremental: false, types: [], strict: true, strictNullChecks: true, isolatedModules: true, useDefineForClassFields: true, moduleResolution: 'NodeNext', paths: { '#a': ['./a.ts'] } },
                    include: ['**/*'],
                },
                'libs/no-base/tsconfig.json': { compilerOptions: { noEmit: true } },
                'libs/missing-node/package.json': { name: '@test/missing-node', description: 'Valid package', type: 'module' },
                'libs/missing-node/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { types: ['node'] } },
                'libs/override-default/package.json': { name: '@test/override-default', description: 'Overrides inherited allowJs', type: 'module' },
                'libs/override-default/tsconfig.json': { extends: '../../tsconfig.allow-js.json', compilerOptions: { allowJs: false } },
                'libs/legacy-target/package.json': { name: '@test/legacy-target', description: 'Legacy target', type: 'module' },
                'libs/legacy-target/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { target: 'es2015', useDefineForClassFields: true } },
                'libs/codegen/package.json': { name: '@test/codegen', description: 'Codegen package', type: 'module', devDependencies: { '@types/node': 'catalog:' }, nx: { targets: { codegen: 'node codegen.ts' } } },
                'libs/codegen/tsconfig.json': { extends: '../../tsconfig.base.json' },
            },
        });

        expect(violations.filter(({ sourceProject }) => sourceProject === 'override-default')).toStrictEqual([]);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'legacy-target')).toStrictEqual([]);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'codegen')).toStrictEqual([]);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'no-base')).toHaveLength(1);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'missing-node')).toHaveLength(1);
        expect(violations.filter(({ sourceProject }) => sourceProject === 'bad-ts')).toHaveLength(11);
    });

    it('autofixes unsorted exports, missing ./package.json placement, and redundant tsconfig options', async () => {
        const result = await fixed({
            projects: { lib: { projectFiles: [] } },
            files: {
                'tsconfig.base.json': { compilerOptions: { composite: true, module: 'nodenext', verbatimModuleSyntax: true } },
                'libs/lib/package.json': {
                    name: '@test/lib',
                    description: 'Autofixed package',
                    type: 'module',
                    exports: { './package.json': './package.json', './zeta': './zeta.ts', './alpha': './alpha.ts' },
                },
                'libs/lib/alpha.ts': '',
                'libs/lib/zeta.ts': '',
                'libs/lib/tsconfig.json': {
                    extends: '../../tsconfig.base.json',
                    compilerOptions: { strict: true, stableTypeOrdering: true, noEmit: true },
                    include: ['**/*'],
                },
            },
        });

        expect(result.before).toHaveLength(5);
        expect(result.after).toStrictEqual([]);

        const pkg = result.read('libs/lib/package.json');
        const tsconfig = result.read('libs/lib/tsconfig.json');

        expect(pkg).toMatch(/"\.\/alpha".*"\.\/zeta".*"\.\/package\.json"/su);
        expect(tsconfig).not.toContain('stableTypeOrdering');
        expect(tsconfig).not.toContain('"include"');
        expect(tsconfig).toContain('"noEmit": true');
    });
});
