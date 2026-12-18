import { join } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import typescriptRule from '@rasm/conformance/typescript/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = { libraries: ['libs/typescript'], names: { 'libs/typescript/web': '@example/web-' } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('typescript', () => {
    it('refuses manifest fields a workspace package must not state and leaves the root manifest and prose descriptions alone', async ({ workspace }) => {
        const file = 'libs/typescript/web/routing/package.json';
        const violations = await runRule(workspace, typescriptRule, OPTIONS, {
            projects: { root: { root: '.' }, routing: { root: 'libs/typescript/web/routing' }, undescribed: {}, prose: {} },
            files: {
                'package.json': { name: 'workspace', description: 'Workspace root', type: 'module', scripts: { prepare: 'true' } },
                'libs/typescript/web/routing/project.json': {},
                [file]: { name: '@example/routing', description: 'A routing library.', main: './dist/ok.js', scripts: { build: 'tsc' }, dependencies: { effect: '^4.0.0' } },
                'libs/undescribed/package.json': { name: '@test/undescribed', type: 'module' },
                'libs/prose/package.json': { name: '@test/prose', description: 'A sentence ending with a period.', type: 'module', imports: { '#/*': './src/*.ts' } },
            },
        });

        expect(violations).toStrictEqual([
            ...[
                'must set "type": "module"',
                'must not declare package.json scripts, infer targets through Nx plugins instead',
                'must not carry a sibling project.json alongside package.json',
                'must declare sideEffects in a library package manifest',
                'must omit legacy main field, expose entry points through exports',
                'dependencies.effect must use catalog: or workspace: specifier instead of "^4.0.0"',
                'must be named @example/web-routing under libs/typescript/web/routing',
            ].map((message) => ({ sourceProject: 'routing', file, message })),
            { sourceProject: 'undescribed', file: 'libs/undescribed/package.json', message: 'omits package description' },
        ]);
    });

    it('refuses open, unsorted, misplaced, and dangling exports and accepts each closed 1:1 form', async ({ workspace }) => {
        const violations = await runRule(workspace, typescriptRule, OPTIONS, {
            projects: { app: {}, misplaced: {}, shorthand: {}, hosting: { root: 'libs/typescript/web/hosting' }, plugin: {}, wasm: {}, 'good-types': {}, 'bad-types-path': {}, 'bad-types-extra': {} },
            files: {
                'libs/app/package.json': { name: '@test/app', description: 'Client', type: 'module', exports: { './zeta': './zeta.ts', './client': './client.ts', './package.json': './package.json' } },
                'libs/app/client.ts/marker': '',
                'libs/app/zeta.ts': '',
                'libs/misplaced/package.json': { name: '@test/misplaced', description: 'Misplaced', type: 'module', exports: { './package.json': './package.json', './entry': './entry.ts' } },
                'libs/misplaced/entry.ts': '',
                'libs/shorthand/package.json': { name: '@test/shorthand', description: 'Shorthand', type: 'module', exports: './entry.ts' },
                'libs/shorthand/entry.ts': '',
                'libs/typescript/web/hosting/package.json': {
                    name: '@example/web-hosting',
                    description: 'Web hosting library',
                    type: 'module',
                    sideEffects: false,
                    exports: { './button': './button.tsx', './cjs': './cjs.cts', './entry': './entry.mts', './server': { workerd: './server/worker.ts', default: './server/node.ts' }, './styles.css': './styles.css', './tsconfig.base.json': './tsconfig.base.json', './package.json': './package.json' },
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
                    exports: { '.': './plugin.ts', './executors.json': './executors.json', './executors/*/executor': './executors/*/executor.ts', './generators.json': './generators.json', './generators/*/generator': './generators/*/generator.ts', './package.json': './package.json' },
                },
                'libs/plugin/plugin.ts': '',
                'libs/plugin/executors.json': { executors: {} },
                'libs/plugin/generators.json': { generators: {} },
                'libs/wasm/package.json': { name: '@test/wasm', description: 'Prebuilt wasm', type: 'module', exports: { '.': { types: './dist/index.d.mts', default: './dist/index.mjs' }, './dist/*.wasm': './dist/*.wasm', './package.json': './package.json' } },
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

        expect(violations).toStrictEqual([
            { sourceProject: 'app', file: 'libs/app/package.json', message: 'exports names missing file libs/app/client.ts' },
            { sourceProject: 'app', file: 'libs/app/package.json', message: 'exports keys must be sorted alphabetically' },
            { sourceProject: 'misplaced', file: 'libs/misplaced/package.json', message: 'exports must place "./package.json" last' },
            { sourceProject: 'shorthand', file: 'libs/shorthand/package.json', message: 'exports must expose "./package.json": "./package.json"' },
            { sourceProject: 'bad-types-path', file: 'libs/bad-types-path/package.json', message: 'export "./client" violates closed 1:1 exports' },
            { sourceProject: 'bad-types-extra', file: 'libs/bad-types-extra/package.json', message: 'export "./client" violates closed 1:1 exports' },
        ]);
    });

    it('requires files covering every export target of a publishable package and nothing of a private one', async ({ workspace }) => {
        const violations = await runRule(workspace, typescriptRule, OPTIONS, {
            projects: { good: {}, 'no-files': {}, uncovered: {}, 'private-pkg': {} },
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
                'libs/no-files/package.json': { name: '@test/no-files', version: '0.1.0', description: 'Published package missing files field', type: 'module', exports: { './entry': './entry.ts', './package.json': './package.json' } },
                'libs/no-files/entry.ts': '',
                'libs/uncovered/package.json': { name: '@test/uncovered', version: '0.1.0', description: 'Published package omitting CSS from files', type: 'module', files: ['dist/**/*.js'], exports: { './entry': './entry.ts', './styles/base.css': './styles/base.css', './package.json': './package.json' } },
                'libs/uncovered/entry.ts': '',
                'libs/uncovered/styles/base.css': '',
                'libs/private-pkg/package.json': { name: '@test/private-pkg', version: '0.1.0', private: true, description: 'Private package without files', type: 'module', exports: { './entry': './entry.ts', './package.json': './package.json' } },
                'libs/private-pkg/entry.ts': '',
            },
        });

        expect(violations).toStrictEqual([
            { sourceProject: 'no-files', file: 'libs/no-files/package.json', message: 'publishable package must declare files covering exports' },
            { sourceProject: 'uncovered', file: 'libs/uncovered/package.json', message: 'publishable package files omits export target ./styles/base.css' },
        ]);
    });

    it('refuses catalog specifiers the workspace catalogs lack and aligned groups pinning more than one version', async ({ workspace }) => {
        const violations = await runRule(workspace, typescriptRule, OPTIONS, {
            projects: { lib: {} },
            files: {
                'nx.json': { plugins: [{ plugin: '@test/upgrade', options: { aligned: { effect: ['effect', '@effect/platform-*', '@effect/vitest'], vitest: ['vitest', '@vitest/*'], oxlint: ['oxlint', '@oxlint/*'] } } }] },
                'pnpm-workspace.yaml': ['catalog:', '  effect: 4.2.1', '  "@effect/platform-node": 4.2.0', '  vitest: 5.2.0', '  "@vitest/ui": 5.2.0', '  oxlint: 1.97.0', '  "@oxlint/plugins": 1.96.0', 'catalogs:', '  peers:', '    effect: ^4.2.1'].join('\n'),
                'libs/lib/package.json': { name: '@test/lib', description: 'Catalog consumer', type: 'module', dependencies: { effect: 'catalog:', ghost: 'catalog:' }, peerDependencies: { effect: 'catalog:peers', missingPeer: 'catalog:peers' } },
            },
        });

        expect(violations).toStrictEqual([
            { file: 'pnpm-workspace.yaml', message: 'aligned catalog group "effect" pins mismatched versions: 4.2.1 (effect); 4.2.0 (@effect/platform-node)' },
            { file: 'pnpm-workspace.yaml', message: 'aligned catalog group "oxlint" pins mismatched versions: 1.97.0 (oxlint); 1.96.0 (@oxlint/plugins)' },
            { sourceProject: 'lib', file: 'libs/lib/package.json', message: 'dependencies.ghost references missing catalog: entry in pnpm-workspace.yaml' },
            { sourceProject: 'lib', file: 'libs/lib/package.json', message: 'peerDependencies.missingPeer references missing catalog:peers entry in pnpm-workspace.yaml' },
        ]);
    });

    it('refuses unparsable configs, excludes that restate defaults or drop outDir on an emitting config, and a manifest inside an outDir', async ({ workspace }) => {
        const violations = await runRule(workspace, typescriptRule, OPTIONS, {
            projects: { bad: {}, defaults: {}, 'omit-out': {}, 'empty-exclude': {}, solution: {}, 'no-emit': {}, 'out-pkg': {}, 'root-out': {}, browser: {} },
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

        const tsconfig: unknown = expect.stringMatching(/^does not parse as a tsconfig, .+/v);
        const manifest: unknown = expect.stringMatching(/^does not parse as a package manifest, .+/v);

        expect(violations).toStrictEqual([
            { sourceProject: 'bad', file: 'libs/bad/tsconfig.json', message: tsconfig },
            { sourceProject: 'bad', file: 'libs/bad/package.json', message: manifest },
            { sourceProject: 'defaults', file: 'libs/defaults/tsconfig.json', message: 'exclude restates TypeScript default excludes, drop it' },
            { sourceProject: 'omit-out', file: 'libs/omit-out/tsconfig.json', message: 'exclude on an emitting config must include outDir' },
            { sourceProject: 'empty-exclude', file: 'libs/empty-exclude/tsconfig.json', message: 'exclude on an emitting config must include outDir' },
            { sourceProject: 'out-pkg', file: 'libs/out-pkg/dist/package.json', message: 'sits in an outDir, where it breaks Node ESM package resolution' },
        ]);
    });

    it('refuses tsconfig options restating a compiler default or the base, and @types/node no tsconfig reads', async ({ workspace }) => {
        const violations = await runRule(workspace, typescriptRule, OPTIONS, {
            projects: { 'bad-ts': {}, 'no-base': {}, 'missing-node': {}, 'override-default': {}, 'legacy-target': {}, codegen: {} },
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

        expect(violations).toStrictEqual([
            ...[
                'sets "composite": false, omit it or set "noEmit": true',
                'sets "incremental": false, omit it so TypeScript keeps incremental build info',
                'declares compilerOptions.paths, resolve package subpaths through package.json instead',
                'states an include its base or the TypeScript default already selects, drop it',
                ...['types', 'strict', 'strictNullChecks', 'isolatedModules', 'useDefineForClassFields', 'moduleResolution'].map((option) => `states redundant compilerOptions.${option}, drop it`),
            ].map((message) => ({ sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message })),
            { sourceProject: 'no-base', file: 'libs/no-base/tsconfig.json', message: 'concrete tsconfig must extend tsconfig.base.json directly or transitively' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/package.json', message: "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies" },
            { sourceProject: 'missing-node', file: 'libs/missing-node/package.json', message: "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies" },
        ]);
    });

    it('sorts exports with ./package.json last and drops redundant tsconfig entries, leaving nothing to report', async ({ workspace }) => {
        const manifest = 'libs/lib/package.json';
        const tsconfig = 'libs/lib/tsconfig.json';
        const violations = await runRule(workspace, typescriptRule, OPTIONS, {
            projects: { lib: {} },
            files: {
                'tsconfig.base.json': { compilerOptions: { composite: true, module: 'nodenext', verbatimModuleSyntax: true } },
                [manifest]: { name: '@test/lib', description: 'Autofixed package', type: 'module', exports: { './package.json': './package.json', './zeta': './zeta.ts', './alpha': './alpha.ts' } },
                'libs/lib/alpha.ts': '',
                'libs/lib/zeta.ts': '',
                [tsconfig]: { extends: '../../tsconfig.base.json', compilerOptions: { strict: true, stableTypeOrdering: true, noEmit: true }, include: ['**/*'] },
            },
        });

        expect(violations).toStrictEqual([
            ...['states an include its base or the TypeScript default already selects, drop it', 'states redundant compilerOptions.strict, drop it', 'states redundant compilerOptions.stableTypeOrdering, drop it'].map((message) => ({ sourceProject: 'lib', file: tsconfig, message })),
            ...['exports keys must be sorted alphabetically', 'exports must place "./package.json" last'].map((message) => ({ sourceProject: 'lib', file: manifest, message })),
        ]);
        expect(Object.keys(readJsonFile<{ readonly exports: object }>(join(workspace.root, manifest)).exports)).toStrictEqual(['./alpha', './zeta', './package.json']);
        expect(readJsonFile(join(workspace.root, tsconfig))).toStrictEqual({ extends: '../../tsconfig.base.json', compilerOptions: { noEmit: true } });
        await expect(runRule(workspace, typescriptRule, OPTIONS, { projects: { lib: {} } })).resolves.toStrictEqual([]);
    });
});
