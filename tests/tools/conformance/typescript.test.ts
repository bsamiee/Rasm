import rule from '@rasm/conformance/typescript/rule';
import { describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const matching = (pattern: RegExp): unknown => expect.stringMatching(pattern);

const checked = reported(rule, undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('typescript', () => {
    it('reports unparseable configs and manifests, exclude defects, outDir package.json except when outDir equals root, and missing export files scoped to owning outputs', async () => {
        const expected = [
            { sourceProject: 'bad', file: 'libs/bad/tsconfig.json', message: matching(/^does not parse as a tsconfig/u) },
            { sourceProject: 'bad', file: 'libs/bad/package.json', message: matching(/^does not parse as a package manifest/u) },
            { sourceProject: 'defaults', file: 'libs/defaults/tsconfig.json', message: 'exclude restates TypeScript default excludes, drop it' },
            { sourceProject: 'omit-out', file: 'libs/omit-out/tsconfig.json', message: 'exclude on an emitting config must include outDir' },
            { sourceProject: 'out-pkg', file: 'libs/out-pkg/dist/package.json', message: 'sits in an outDir, where it breaks Node ESM package resolution' },
            { sourceProject: 'consumer', file: 'libs/consumer/package.json', message: 'exports names missing file libs/consumer/dist/secret.js' },
            { sourceProject: 'consumer', file: 'libs/consumer/package.json', message: 'export "./secret" violates closed 1:1 exports' },
        ];

        const violations = await checked({
            projects: {
                bad: { projectFiles: [] },
                defaults: { projectFiles: [] },
                'omit-out': { projectFiles: [] },
                'no-emit': { projectFiles: [] },
                'out-pkg': { projectFiles: [] },
                'root-out': { projectFiles: [] },
                provider: { projectFiles: [], targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/libs/consumer/dist'] } } },
                consumer: { projectFiles: [] },
            },
            files: {
                'libs/bad/tsconfig.json': '{ invalid json',
                'libs/bad/package.json': '{ invalid json',
                'libs/defaults/tsconfig.json': { compilerOptions: { outDir: 'dist' }, exclude: ['node_modules', 'dist/**'] },
                'libs/omit-out/tsconfig.json': { compilerOptions: { outDir: 'dist' }, exclude: ['**/*.node.ts'] },
                'libs/omit-out/tsconfig.valid.json': { compilerOptions: { outDir: 'dist' }, exclude: ['dist', '**/*.node.ts'] },
                'libs/no-emit/tsconfig.json': { compilerOptions: { noEmit: true, outDir: 'dist' }, exclude: ['*.workers.test.ts'] },
                'libs/out-pkg/tsconfig.json': { compilerOptions: { outDir: 'dist' } },
                'libs/out-pkg/dist/package.json': {},
                'libs/root-out/tsconfig.json': { compilerOptions: { outDir: '.' } },
                'libs/root-out/package.json': { name: '@test/root-out', description: 'Root outDir package', type: 'module' },
                'libs/consumer/package.json': { name: '@test/consumer', description: 'Consumer package', type: 'module', exports: { './secret': './dist/secret.js', './package.json': './package.json' } },
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('enforces tsconfig hygiene with case-insensitive defaults, preserves overrides back to defaults, gates useDefineForClassFields on ES2022+, and checks @types/node parity', async () => {
        const expected = [
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'sets "composite": false, omit it or set "noEmit": true' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'declares compilerOptions.paths, resolve package subpaths through package.json instead' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant include: ["**/*"], drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant compilerOptions.types, drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant compilerOptions.strict, drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant compilerOptions.moduleResolution, drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'references forbidden src/, internal/, or index.ts path' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/package.json', message: "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies" },
            { sourceProject: 'missing-node', file: 'libs/missing-node/package.json', message: "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies" },
        ];

        const violations = await checked({
            projects: {
                'bad-ts': { projectFiles: [] },
                'missing-node': { projectFiles: [] },
                'override-default': { projectFiles: [] },
                'legacy-target': { projectFiles: [] },
                codegen: { projectFiles: [] },
                wasm: { projectFiles: [] },
            },
            files: {
                'tsconfig.base.json': { compilerOptions: { composite: true, module: 'nodenext', types: [] } },
                'tsconfig.allow-js.json': { compilerOptions: { allowJs: true, types: [] } },
                'libs/bad-ts/package.json': { name: '@test/bad-ts', description: 'Valid package description', type: 'module', devDependencies: { '@types/node': 'catalog:' } },
                'libs/bad-ts/tsconfig.json': {
                    extends: '../../tsconfig.base.json',
                    compilerOptions: { composite: false, types: [], strict: true, moduleResolution: 'NodeNext', paths: { '#alias': ['./internal/a.ts'] } },
                    include: ['**/*'],
                },
                'libs/missing-node/package.json': { name: '@test/missing-node', description: 'Valid package description', type: 'module' },
                'libs/missing-node/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { types: ['node'] } },
                'libs/override-default/package.json': { name: '@test/override-default', description: 'Overrides inherited allowJs back to false', type: 'module' },
                'libs/override-default/tsconfig.json': { extends: '../../tsconfig.allow-js.json', compilerOptions: { allowJs: false } },
                'libs/legacy-target/package.json': { name: '@test/legacy-target', description: 'Legacy target keeping useDefineForClassFields', type: 'module' },
                'libs/legacy-target/tsconfig.json': { compilerOptions: { target: 'es2015', useDefineForClassFields: true } },
                'libs/codegen/package.json': { name: '@test/codegen', description: 'Codegen package', type: 'module', devDependencies: { '@types/node': 'catalog:' }, nx: { targets: { codegen: { command: 'node codegen.ts' } } } },
                'libs/codegen/tsconfig.json': { extends: '../../tsconfig.base.json' },
                'libs/wasm/package.json': {
                    name: '@test/wasm',
                    description: 'Prebuilt WebAssembly package without tsconfig',
                    type: 'module',
                    exports: { '.': { types: './dist/index.d.mts', default: './dist/index.mjs' }, './dist/*.wasm': './dist/*.wasm', './package.json': './package.json' },
                    devDependencies: { '@types/node': 'catalog:', tsdown: 'catalog:' },
                },
                'libs/wasm/dist/index.d.mts': '',
                'libs/wasm/dist/index.mjs': '',
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('enforces manifest invariants, closed 1:1 exports including .tsx/.mts, sorted export keys, and unified publishConfig parity', async () => {
        const expected = [
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'must set "type": "module"' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'must not declare package.json scripts, infer targets through Nx plugins instead' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'must not carry a sibling project.json alongside package.json' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'must omit legacy main field, expose entry points through exports' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'must declare sideEffects in libs/typescript/ package manifest' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'dependencies.effect must use catalog: or workspace: specifier instead of "^4.0.0"' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'must be named @rasm/web-routing under libs/typescript/web/routing' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'description must not end with a period' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'description must not open with an article' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'references forbidden src/, internal/, or index.ts path' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'exports must expose "./package.json": "./package.json"' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'publishConfig.exports must expose "./package.json": "./package.json"' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'exports keys must be sorted alphabetically' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'export "./s3" violates closed 1:1 exports' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'exports and publishConfig.exports disagree on subpath "./stale"' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'publishConfig.exports["./ok"] does not match exports' },
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'publishConfig.imports["#/*"] does not match imports' },
            { sourceProject: 'misplaced-pkg', file: 'libs/misplaced-pkg/package.json', message: 'exports must place "./package.json" last' },
        ];

        const violations = await checked({
            projects: {
                root: { root: '.', projectFiles: [] },
                'bad-web': { root: 'libs/typescript/web/routing', projectFiles: [] },
                'misplaced-pkg': { projectFiles: [] },
                good: { root: 'libs/typescript/web/hosting', projectFiles: [] },
                plugin: { projectFiles: [] },
            },
            files: {
                'package.json': { name: 'rasm', description: 'Workspace root', type: 'module', scripts: { prepare: 'true' } },
                'libs/typescript/web/routing/project.json': {},
                'libs/typescript/web/routing/package.json': {
                    name: '@rasm/routing',
                    description: 'A routing library.',
                    main: './dist/ok.js',
                    scripts: { build: 'tsc' },
                    dependencies: { effect: '^4.0.0' },
                    imports: { '#/*': './*.ts' },
                    exports: { './s3': './src/index.ts', './ok': './ok.ts' },
                    publishConfig: {
                        imports: { '#/*': './*.ts' },
                        exports: { './ok': './dist/wrong.js', './s3': './dist/src/index.js', './stale': './dist/stale.js' },
                    },
                },
                'libs/typescript/web/routing/ok.ts': '',
                'libs/typescript/web/routing/src/index.ts': '',
                'libs/typescript/web/routing/tsconfig.json': {},
                'libs/misplaced-pkg/package.json': {
                    name: '@test/misplaced-pkg',
                    description: 'Misplaced package.json export',
                    type: 'module',
                    exports: { './package.json': './package.json', './entry': './entry.ts' },
                },
                'libs/misplaced-pkg/entry.ts': '',
                'libs/typescript/web/hosting/package.json': {
                    name: '@rasm/web-hosting',
                    description: 'Web hosting library',
                    type: 'module',
                    sideEffects: false,
                    imports: { '#/*': './*.ts', '#css-tree': { types: 'css-tree', default: 'css-tree/dist/csstree.esm' } },
                    exports: {
                        './button': './button.tsx',
                        './entry': './entry.mts',
                        './server': { workerd: './server/worker.ts', default: './server/node.ts' },
                        './styles.css': './styles.css',
                        './tsconfig.base.json': './tsconfig.base.json',
                        './package.json': './package.json',
                    },
                    publishConfig: {
                        imports: { '#/*': './dist/*.js', '#css-tree': { types: 'css-tree', default: 'css-tree/dist/csstree.esm' } },
                        exports: {
                            './button': './dist/button.js',
                            './entry': './dist/entry.mjs',
                            './server': { workerd: './dist/server/worker.js', default: './dist/server/node.js' },
                            './styles.css': './styles.css',
                            './tsconfig.base.json': './tsconfig.base.json',
                            './package.json': './package.json',
                        },
                    },
                },
                'libs/typescript/web/hosting/button.tsx': '',
                'libs/typescript/web/hosting/entry.mts': '',
                'libs/typescript/web/hosting/server/worker.ts': '',
                'libs/typescript/web/hosting/server/node.ts': '',
                'libs/typescript/web/hosting/styles.css': '',
                'libs/typescript/web/hosting/tsconfig.base.json': {},
                'libs/typescript/web/hosting/tsconfig.json': {},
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
                    publishConfig: {
                        exports: {
                            '.': './dist/plugin.js',
                            './executors.json': './executors.json',
                            './executors/*/executor': './dist/executors/*/executor.js',
                            './generators.json': './generators.json',
                            './generators/*/generator': './dist/generators/*/generator.js',
                            './package.json': './package.json',
                        },
                    },
                },
                'libs/plugin/plugin.ts': '',
                'libs/plugin/executors.json': { executors: {} },
                'libs/plugin/generators.json': { generators: {} },
                'libs/plugin/tsconfig.json': {},
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });
});
