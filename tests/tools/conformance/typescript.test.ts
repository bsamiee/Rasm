import { resolveRule } from '@nx/conformance/resolve-rule';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = { libraries: ['libs/typescript'], names: { 'libs/typescript/web': '@rasm/web-' } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const matching = (pattern: RegExp): unknown => expect.stringMatching(pattern);

const { data: resolved, error: unresolved } = await resolveRule({ rule: './tools/conformance/typescript/rule.ts', options: OPTIONS });
assert(resolved !== null, String(unresolved));
const checked = reported(resolved.ruleModule, OPTIONS);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('typescript', () => {
    it('reports unparseable configs and manifests, exclude defects, outDir package.json except when outDir equals root, and missing export files scoped to owning outputs', async () => {
        const expected = [
            { sourceProject: 'bad', file: 'libs/bad/tsconfig.json', message: matching(/^does not parse as a tsconfig/u) },
            { sourceProject: 'bad', file: 'libs/bad/package.json', message: matching(/^does not parse as a package manifest/u) },
            { sourceProject: 'defaults', file: 'libs/defaults/tsconfig.json', message: 'exclude restates TypeScript default excludes, drop it' },
            { sourceProject: 'omit-out', file: 'libs/omit-out/tsconfig.json', message: 'exclude on an emitting config must include outDir' },
            { sourceProject: 'empty-exclude', file: 'libs/empty-exclude/tsconfig.json', message: 'exclude on an emitting config must include outDir' },
            { sourceProject: 'non-solution', file: 'libs/non-solution/tsconfig.json', message: 'exclude on an emitting config must include outDir' },
            { sourceProject: 'out-pkg', file: 'libs/out-pkg/dist/package.json', message: 'sits in an outDir, where it breaks Node ESM package resolution' },
            { sourceProject: 'consumer', file: 'libs/consumer/package.json', message: 'exports names missing file libs/consumer/dist/secret.js' },
            { sourceProject: 'consumer', file: 'libs/consumer/package.json', message: 'export "./secret" violates closed 1:1 exports' },
        ];

        const violations = await checked({
            projects: {
                bad: { projectFiles: [] },
                defaults: { projectFiles: [] },
                'omit-out': { projectFiles: [] },
                'empty-exclude': { projectFiles: [] },
                'non-solution': { projectFiles: [] },
                solution: { projectFiles: [] },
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
                'libs/omit-out/tsconfig.valid.json': { compilerOptions: { outDir: 'dist' }, exclude: ['${configDir}/dist', '**/*.node.ts'] },
                'libs/empty-exclude/tsconfig.json': { compilerOptions: { outDir: 'dist' }, exclude: [] },
                'libs/non-solution/tsconfig.json': { files: [], include: ['**/*.ts'], references: [{ path: './tsconfig.lib.json' }], compilerOptions: { outDir: 'dist' }, exclude: ['**/*.test.ts'] },
                'libs/non-solution/tsconfig.lib.json': { compilerOptions: { composite: true } },
                'libs/non-solution/entry.ts': 'export const value = 1;\n',
                'libs/solution/tsconfig.json': { files: [], references: [{ path: './tsconfig.lib.json' }], compilerOptions: { outDir: 'dist' }, exclude: ['**/*.test.ts'] },
                'libs/solution/tsconfig.lib.json': { compilerOptions: { composite: true } },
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
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant compilerOptions.strictNullChecks, drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant compilerOptions.isolatedModules, drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant compilerOptions.useDefineForClassFields, drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'states redundant compilerOptions.moduleResolution, drop it' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/tsconfig.json', message: 'references forbidden src/, internal/, or index.ts path' },
            { sourceProject: 'bad-rootdir', file: 'libs/bad-rootdir/tsconfig.json', message: 'references forbidden src/, internal/, or index.ts path' },
            { sourceProject: 'bad-ts', file: 'libs/bad-ts/package.json', message: "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies" },
            { sourceProject: 'missing-node', file: 'libs/missing-node/package.json', message: "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies" },
        ];

        const violations = await checked({
            projects: {
                'bad-ts': { projectFiles: [] },
                'bad-rootdir': { projectFiles: [] },
                'missing-node': { projectFiles: [] },
                'override-default': { projectFiles: [] },
                'legacy-target': { projectFiles: [] },
                codegen: { projectFiles: [] },
                'codegen-shorthand': { projectFiles: [] },
                wasm: { projectFiles: [] },
            },
            files: {
                'tsconfig.base.json': { compilerOptions: { composite: true, module: 'nodenext', verbatimModuleSyntax: true, types: [] } },
                'tsconfig.allow-js.json': { compilerOptions: { allowJs: true, types: [] } },
                'libs/bad-ts/package.json': { name: '@test/bad-ts', description: 'Valid package description', type: 'module', devDependencies: { '@types/node': 'catalog:' } },
                'libs/bad-ts/tsconfig.json': {
                    extends: '../../tsconfig.base.json',
                    compilerOptions: { composite: false, types: [], strict: true, strictNullChecks: true, isolatedModules: true, useDefineForClassFields: true, moduleResolution: 'NodeNext', paths: { '#alias': ['./internal/a.ts'] } },
                    include: ['**/*'],
                },
                'libs/bad-rootdir/tsconfig.json': { compilerOptions: { rootDir: 'src' } },
                'libs/missing-node/package.json': { name: '@test/missing-node', description: 'Valid package description', type: 'module' },
                'libs/missing-node/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { types: ['node'] } },
                'libs/override-default/package.json': { name: '@test/override-default', description: 'Overrides inherited allowJs back to false', type: 'module' },
                'libs/override-default/tsconfig.json': { extends: '../../tsconfig.allow-js.json', compilerOptions: { allowJs: false } },
                'libs/legacy-target/package.json': { name: '@test/legacy-target', description: 'Legacy target keeping useDefineForClassFields', type: 'module' },
                'libs/legacy-target/tsconfig.json': { compilerOptions: { target: 'es2015', useDefineForClassFields: true } },
                'libs/codegen/package.json': { name: '@test/codegen', description: 'Codegen package', type: 'module', devDependencies: { '@types/node': 'catalog:' }, nx: { targets: { codegen: { command: 'node codegen.ts' } } } },
                'libs/codegen/tsconfig.json': { extends: '../../tsconfig.base.json' },
                'libs/codegen-shorthand/package.json': { name: '@test/codegen-shorthand', description: 'Shorthand codegen package', type: 'module', devDependencies: { '@types/node': 'catalog:' }, nx: { targets: { codegen: 'node codegen.ts' } } },
                'libs/codegen-shorthand/tsconfig.json': { extends: '../../tsconfig.base.json' },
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
            { sourceProject: 'bad-web', file: 'libs/typescript/web/routing/package.json', message: 'must declare sideEffects in a library package manifest' },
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
            { sourceProject: 'incomplete-pub', file: 'libs/incomplete-pub/package.json', message: 'omits package description' },
            { sourceProject: 'incomplete-pub', file: 'libs/incomplete-pub/package.json', message: 'publishConfig must define exports matching manifest exports' },
            { sourceProject: 'missing-pub-imports', file: 'libs/missing-pub-imports/package.json', message: 'publishConfig must define imports matching manifest imports' },
            { sourceProject: 'missing-pub-imports', file: 'libs/missing-pub-imports/package.json', message: 'publishConfig.exports["./server"] does not match exports' },
            { sourceProject: 'string-exports', file: 'libs/string-exports/package.json', message: 'exports must expose "./package.json": "./package.json"' },
        ];

        const violations = await checked({
            projects: {
                root: { root: '.', projectFiles: [] },
                'bad-web': { root: 'libs/typescript/web/routing', projectFiles: [] },
                'misplaced-pkg': { projectFiles: [] },
                'incomplete-pub': { projectFiles: [] },
                'missing-pub-imports': { projectFiles: [] },
                'string-exports': { projectFiles: [] },
                good: { root: 'libs/typescript/web/hosting', projectFiles: [] },
                plugin: { projectFiles: [] },
            },
            files: {
                'tsconfig.base.json': {},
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
                'libs/incomplete-pub/package.json': {
                    name: '@test/incomplete-pub',
                    type: 'module',
                    exports: { './entry': './entry.ts', './package.json': './package.json' },
                    publishConfig: { access: 'public' },
                },
                'libs/incomplete-pub/entry.ts': '',
                'libs/incomplete-pub/tsconfig.json': {},
                'libs/missing-pub-imports/package.json': {
                    name: '@test/missing-pub-imports',
                    description: 'Package missing publishConfig imports and mismatched conditional export',
                    type: 'module',
                    imports: { '#/*': './*.ts' },
                    exports: { './server': { workerd: './server/worker.ts', default: './server/node.ts' }, './package.json': './package.json' },
                    publishConfig: { exports: { './server': { workerd: './dist/server/wrong.js', default: './dist/server/node.js' }, './package.json': './package.json' } },
                },
                'libs/missing-pub-imports/server/worker.ts': '',
                'libs/missing-pub-imports/server/node.ts': '',
                'libs/missing-pub-imports/tsconfig.json': {},
                'libs/string-exports/package.json': {
                    name: '@test/string-exports',
                    description: 'String shorthand exports package',
                    type: 'module',
                    exports: './entry.ts',
                },
                'libs/string-exports/entry.ts': '',
                'libs/typescript/web/hosting/package.json': {
                    name: '@rasm/web-hosting',
                    description: 'Web hosting library',
                    type: 'module',
                    sideEffects: false,
                    imports: { '#/*': './*.ts', '#helper': './helper.ts', '#css-tree': { types: 'css-tree', default: 'css-tree/dist/csstree.esm' } },
                    exports: {
                        './button': './button.tsx',
                        './cjs': './cjs.cts',
                        './entry': './entry.mts',
                        './server': { workerd: './server/worker.ts', default: './server/node.ts' },
                        './styles.css': './styles.css',
                        './tsconfig.base.json': './tsconfig.base.json',
                        './package.json': './package.json',
                    },
                    publishConfig: {
                        imports: { '#/*': './dist/*.js', '#helper': './dist/helper.js', '#css-tree': { types: 'css-tree', default: 'css-tree/dist/csstree.esm' } },
                        exports: {
                            './button': './dist/button.js',
                            './cjs': './dist/cjs.cjs',
                            './entry': './dist/entry.mjs',
                            './server': { workerd: './dist/server/worker.js', default: './dist/server/node.js' },
                            './styles.css': './styles.css',
                            './tsconfig.base.json': './tsconfig.base.json',
                            './package.json': './package.json',
                        },
                    },
                },
                'libs/typescript/web/hosting/button.tsx': '',
                'libs/typescript/web/hosting/cjs.cts': '',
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

    it('allows closed types-only subpath exports for ambient declarations and rejects wrong paths or extra keys', async () => {
        const expected = [
            { sourceProject: 'bad-types-path', file: 'libs/bad-types-path/package.json', message: 'export "./client" violates closed 1:1 exports' },
            { sourceProject: 'bad-types-path', file: 'libs/bad-types-path/package.json', message: 'publishConfig.exports["./client"] does not match exports' },
            { sourceProject: 'bad-types-extra', file: 'libs/bad-types-extra/package.json', message: 'export "./client" violates closed 1:1 exports' },
            { sourceProject: 'bad-types-extra', file: 'libs/bad-types-extra/package.json', message: 'publishConfig.exports["./client"] does not match exports' },
            { sourceProject: 'bad-pub-types', file: 'libs/bad-pub-types/package.json', message: 'publishConfig.exports["./client"] does not match exports' },
        ];

        const violations = await checked({
            projects: {
                'good-types': { projectFiles: [] },
                'bad-types-path': { projectFiles: [] },
                'bad-types-extra': { projectFiles: [] },
                'bad-pub-types': { projectFiles: [] },
            },
            files: {
                'libs/good-types/package.json': {
                    name: '@test/good-types',
                    description: 'Ambient client declaration export',
                    type: 'module',
                    exports: { './client': { types: './client.d.ts' }, './package.json': './package.json' },
                    publishConfig: { exports: { './client': { types: './client.d.ts' }, './package.json': './package.json' } },
                },
                'libs/good-types/client.d.ts': '',
                'libs/good-types/tsconfig.json': {},
                'libs/bad-types-path/package.json': {
                    name: '@test/bad-types-path',
                    description: 'Wrong types path for subpath',
                    type: 'module',
                    exports: { './client': { types: './other.d.ts' }, './package.json': './package.json' },
                    publishConfig: { exports: { './client': { types: './other.d.ts' }, './package.json': './package.json' } },
                },
                'libs/bad-types-path/other.d.ts': '',
                'libs/bad-types-path/tsconfig.json': {},
                'libs/bad-types-extra/package.json': {
                    name: '@test/bad-types-extra',
                    description: 'Extra condition beside ambient types',
                    type: 'module',
                    exports: { './client': { types: './client.d.ts', default: './client.ts' }, './package.json': './package.json' },
                    publishConfig: { exports: { './client': { types: './client.d.ts', default: './dist/client.js' }, './package.json': './package.json' } },
                },
                'libs/bad-types-extra/client.d.ts': '',
                'libs/bad-types-extra/client.ts': '',
                'libs/bad-types-extra/tsconfig.json': {},
                'libs/bad-pub-types/package.json': {
                    name: '@test/bad-pub-types',
                    description: 'Mismatched publishConfig types subpath',
                    type: 'module',
                    exports: { './client': { types: './client.d.ts' }, './package.json': './package.json' },
                    publishConfig: { exports: { './client': { types: './dist/client.d.ts' }, './package.json': './package.json' } },
                },
                'libs/bad-pub-types/client.d.ts': '',
                'libs/bad-pub-types/tsconfig.json': {},
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });
});
