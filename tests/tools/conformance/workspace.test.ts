import { resolveRule } from '@nx/conformance/resolve-rule';
import rule from '@rasm/conformance/workspace/rule';
import { Record } from 'effect';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const checked = reported(rule, undefined);
const strictChecked = reported(rule, { strict: true });

const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^@/]+$/u, ''), version } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace', () => {
    it('accepts valid settings, nx and its migration group at one version, bare release and docker tags, selected projects with or without release configuration, and empty release configuration outside the selection', async () => {
        await expect(
            checked(
                {
                    files: { 'nx.json': { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } } },
                    externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/conformance': '24.2.0', '@nx/key': '5.0.0', 'nx-cloud': '19.1.0', effect: '4.2.0' }),
                    projects: { lib: { tags: ['release'], metadata: { technologies: ['typescript'] } }, cli: { release: { version: {} } }, app: { tags: ['docker'], metadata: { platforms: ['darwin'], host: 'rhino' }, release: {} } },
                },
                [],
            ),
        ).resolves.toStrictEqual([]);
    });

    it('reports fabricated technology:*, os:*, and host:* tags and invalid metadata.platforms', async () => {
        const rows = [
            'app | carries fabricated tag technology:dotnet, move it to project metadata instead',
            'app | carries fabricated tag os:darwin, move it to project metadata instead',
            'app | carries fabricated tag host:rhino, move it to project metadata instead',
            'app | states invalid metadata, Expected "darwin" | "linux" | "win32"\n  at ["platforms"][0]',
            'dup | states invalid metadata, Expected an array with unique items\n  at ["platforms"]',
        ];

        await expect(
            checked(
                {
                    files: { 'nx.json': { release: { projects: ['tag:release'] } } },
                    projects: { lib: { tags: ['release'] }, app: { tags: ['technology:dotnet', 'os:darwin', 'host:rhino'], metadata: { platforms: ['macos'] } }, dup: { metadata: { platforms: ['darwin', 'darwin'] } } },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('reports settings outside the schema against nx.json and every version the migration group splits into', async () => {
        const rows = ['nx.json | nx.json/parallel ', 'Installs nx and its migration group at 24.2.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace),'];

        await expect(
            checked(
                {
                    files: { 'nx.json': { parallel: 'many', release: { projects: ['lib'] } } },
                    externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }),
                    projects: { lib: { release: {} } },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('reports release configuration outside the selection', async () => {
        const rows = ['app | holds release configuration outside nx.json release projects'];

        await expect(checked({ files: { 'nx.json': { release: { projects: ['tag:release'] } } }, projects: { lib: { tags: ['release'] }, app: { release: { version: {} } }, cli: { tags: ['release'], release: { version: {} } } } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports the error nx release raises where release names neither projects nor groups and no public library holds a package.json', async () => {
        const rows = ['nx.json | release RELEASE_GROUP_MATCHES_NO_PROJECTS'];

        await expect(checked({ files: { 'nx.json': { release: {} } }, projects: { lib: { release: {} }, app: {} } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports invalid metadata.technologies and metadata.host', async () => {
        const rows = ['empty | states invalid metadata, Missing key\n  at ["technologies"][0]', 'dup | states invalid metadata, Expected an array with unique items\n  at ["technologies"]', 'blank | states invalid metadata, Expected a value with a length of at least 1\n  at ["host"]'];

        await expect(
            checked(
                {
                    files: { 'nx.json': { release: { projects: ['tag:release'] } } },
                    projects: { lib: { tags: ['release'], metadata: { technologies: ['typescript'], host: 'rhino' } }, empty: { metadata: { technologies: [] } }, dup: { metadata: { technologies: ['swift', 'swift'] } }, blank: { metadata: { host: '' } } },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('reports a package.json inside an outDir, exports disagreeing with publishConfig.exports, and missing entry points or schemas', async () => {
        const rows = [
            'bad | libs/bad/dist/package.json | sits in an outDir, where it breaks Node ESM package resolution',
            'bad | libs/bad/package.json | exports and publishConfig.exports disagree on subpath "./extra"',
            'bad | libs/bad/package.json | exports and publishConfig.exports disagree on subpath "./stale"',
            'bad | libs/bad/package.json | exports names missing file libs/bad/missing.ts',
            'bad | libs/bad/executors.json | entry "run" names missing schema libs/bad/executors/run/missing.json',
        ];

        await expect(
            checked(
                {
                    projects: { good: { tags: ['release'], projectFiles: ['index.ts'] }, bad: { projectFiles: ['index.ts'] } },
                    files: {
                        'nx.json': { release: { projects: ['tag:release'] } },
                        'libs/good/package.json': {
                            name: '@test/good',
                            imports: { '#/*': './*.ts' },
                            exports: { '.': './index.ts', './executors.json': './executors.json', './package.json': './package.json' },
                            publishConfig: { imports: { '#/*': './dist/*.js' }, exports: { '.': './dist/index.js', './executors.json': './executors.json', './package.json': './package.json' } },
                            executors: './executors.json',
                        },
                        'libs/good/tsconfig.json': { compilerOptions: { types: ['node'] } },
                        'libs/good/executors.json': { executors: { run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/schema.json' } } },
                        'libs/good/executors/run/schema.json': {},
                        'libs/bad/package.json': {
                            name: '@test/bad',
                            exports: { '.': './index.ts', './extra': './missing.ts' },
                            publishConfig: { exports: { '.': './dist/index.js', './stale': './dist/stale.js' } },
                            executors: './executors.json',
                        },
                        'libs/bad/dist/package.json': {},
                        'libs/bad/tsconfig.json': { compilerOptions: { outDir: 'dist' } },
                        'libs/bad/executors.json': { executors: { alias: './dist/executors/alias/executor#execute', run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/missing.json' } } },
                    },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('resolves all four conformance rules cleanly via @nx/conformance/resolve-rule with ESM default exports', async () => {
        const specs = [
            { rule: './tools/conformance/workspace/rule.ts' },
            { rule: './tools/conformance/workspace/rule.ts', options: { strict: true } },
            { rule: './tools/conformance/targets/rule.ts' },
            { rule: './tools/conformance/tasks/rule.ts' },
            { rule: './tools/conformance/boundaries/rule.ts', options: { layers: { libs: { dependsOn: ['libs'] } } } },
        ] as const;

        const loaded = await Promise.all(specs.map((spec) => resolveRule(spec)));

        loaded.forEach(({ data, error }) => {
            assert(data !== null, String(error));
        });

        expect(loaded.map(({ data }) => data?.ruleModule.name)).toStrictEqual(['workspace', 'workspace', 'targets', 'tasks', 'boundaries']);
    });

    it('reports unparseable tsconfig and package.json files, enforces replaced exclude rules, and scopes produced outputs to the owning project', async () => {
        const rows = [
            'bad | libs/bad/tsconfig.json | does not parse as a tsconfig',
            'bad | libs/bad/package.json | does not parse as a package manifest',
            'defaults | libs/defaults/tsconfig.json | exclude restates TypeScript default excludes, drop it',
            'omit-out | libs/omit-out/tsconfig.json | exclude on an emitting config must include outDir',
            'consumer | libs/consumer/package.json | exports names missing file libs/consumer/dist/secret.js',
        ];

        await expect(
            checked(
                {
                    projects: {
                        bad: { tags: ['release'] },
                        defaults: { tags: ['release'] },
                        'omit-out': { tags: ['release'] },
                        'no-emit': { tags: ['release'] },
                        provider: { tags: ['release'], targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/libs/consumer/dist'] } } },
                        consumer: { tags: ['release'] },
                    },
                    files: {
                        'nx.json': { release: { projects: ['tag:release'] } },
                        'libs/bad/tsconfig.json': '{ invalid json',
                        'libs/bad/package.json': '{ invalid json',
                        'libs/defaults/tsconfig.json': { compilerOptions: { outDir: 'dist' }, exclude: ['node_modules', 'dist/**'] },
                        'libs/omit-out/tsconfig.json': { compilerOptions: { outDir: 'dist' }, exclude: ['**/*.node.ts'] },
                        'libs/omit-out/tsconfig.valid.json': { compilerOptions: { outDir: 'dist' }, exclude: ['dist', '**/*.node.ts'] },
                        'libs/no-emit/tsconfig.json': { compilerOptions: { noEmit: true, outDir: 'dist' }, exclude: ['*.workers.test.ts'] },
                        'libs/consumer/package.json': { name: '@test/consumer', exports: { './secret': './dist/secret.js' } },
                    },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('enforces strict tsconfig hygiene and @types/node manifest parity', async () => {
        const rows = [
            'bad-ts | libs/bad-ts/tsconfig.json | sets "composite": false, omit it or set "noEmit": true',
            'bad-ts | libs/bad-ts/tsconfig.json | declares compilerOptions.paths, resolve package subpaths through package.json instead',
            'bad-ts | libs/bad-ts/tsconfig.json | states redundant include: ["**/*"], drop it',
            'bad-ts | libs/bad-ts/tsconfig.json | states redundant compilerOptions.types, drop it',
            'bad-ts | libs/bad-ts/tsconfig.json | states redundant compilerOptions.strict, drop it',
            'bad-ts | libs/bad-ts/tsconfig.json | states redundant compilerOptions.moduleResolution, drop it',
            "bad-ts | libs/bad-ts/package.json | omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies",
            "missing-node | libs/missing-node/package.json | uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies",
        ];

        await expect(
            strictChecked(
                {
                    projects: {
                        'bad-ts': { tags: ['release'] },
                        'missing-node': { tags: ['release'] },
                        codegen: { tags: ['release'] },
                        wasm: { tags: ['release'] },
                    },
                    files: {
                        'nx.json': { release: { projects: ['tag:release'] } },
                        'tsconfig.base.json': { compilerOptions: { composite: true, module: 'nodenext', types: [] } },
                        'libs/bad-ts/package.json': { name: '@test/bad-ts', description: 'Valid package description', devDependencies: { '@types/node': 'catalog:' } },
                        'libs/bad-ts/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { composite: false, types: [], strict: true, moduleResolution: 'nodenext', paths: { '#alias': ['./a.ts'] } }, include: ['**/*'] },
                        'libs/missing-node/package.json': { name: '@test/missing-node', description: 'Valid package description' },
                        'libs/missing-node/tsconfig.json': { extends: '../../tsconfig.base.json', compilerOptions: { types: ['node'] } },
                        'libs/codegen/package.json': { name: '@test/codegen', description: 'Valid package description', devDependencies: { '@types/node': 'catalog:' }, nx: { targets: { codegen: { command: 'node codegen.ts' } } } },
                        'libs/codegen/tsconfig.json': { extends: '../../tsconfig.base.json' },
                        'libs/wasm/package.json': {
                            name: '@test/wasm',
                            description: 'Prebuilt WebAssembly package without tsconfig',
                            exports: { '.': { types: './dist/index.d.mts', default: './dist/index.mjs' }, './dist/*.wasm': './dist/*.wasm', './package.json': './package.json' },
                            devDependencies: { '@types/node': 'catalog:', tsdown: 'catalog:' },
                        },
                        'libs/wasm/dist/index.d.mts': '',
                        'libs/wasm/dist/index.mjs': '',
                    },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('enforces strict closed 1:1 exports, publishConfig parity, manifest hygiene, web naming, and TypeScript docs links', async () => {
        const rows = [
            'bad-web | libs/typescript/web/routing/package.json | must be named @rasm/web-routing under libs/typescript/web/routing',
            'bad-web | libs/typescript/web/routing/package.json | description must not end with a period',
            'bad-web | libs/typescript/web/routing/package.json | description must not use "alone"',
            'bad-web | libs/typescript/web/routing/package.json | description must not open with an article',
            'bad-web | libs/typescript/web/routing/package.json | exports must expose "./package.json": "./package.json"',
            'bad-web | libs/typescript/web/routing/package.json | publishConfig.exports must expose "./package.json": "./package.json"',
            'bad-web | libs/typescript/web/routing/package.json | export "./s3" violates closed 1:1 exports',
            'bad-web | libs/typescript/web/routing/package.json | publishConfig.exports["./ok"] does not match exports',
            'bad-web | libs/typescript/web/routing/package.json | publishConfig.imports["#/*"] does not match imports',
            'bad-web | libs/typescript/web/routing/package.json | references forbidden src/ or index.ts path',
            'bad-web | libs/typescript/web/routing/package.json | nx.targets.codegen contains a multi-command shell string',
            'docs/TypeScript.md | does not link docs/typescript/Unlinked.md',
        ];

        await expect(
            strictChecked(
                {
                    projects: {
                        'bad-web': { root: 'libs/typescript/web/routing', tags: ['release'] },
                        good: { root: 'libs/typescript/web/hosting', tags: ['release'] },
                        plugin: { tags: ['release'] },
                    },
                    files: {
                        'nx.json': { release: { projects: ['tag:release'] } },
                        'docs/TypeScript.md': '[Linked](typescript/Linked.md)\n',
                        'docs/typescript/Linked.md': '# Linked\n',
                        'docs/typescript/Unlinked.md': '# Unlinked\n',
                        'libs/typescript/web/routing/package.json': {
                            name: '@rasm/routing',
                            description: 'A routing library alone.',
                            imports: { '#/*': './*.ts' },
                            exports: { './ok': './ok.ts', './s3': './src/index.ts' },
                            publishConfig: {
                                imports: { '#/*': './*.ts' },
                                exports: { './ok': './dist/wrong.js', './s3': './dist/src/index.js' },
                            },
                            nx: { targets: { codegen: { command: 'echo a && echo b' } } },
                        },
                        'libs/typescript/web/routing/ok.ts': '',
                        'libs/typescript/web/routing/src/index.ts': '',
                        'libs/typescript/web/routing/tsconfig.json': {},
                        'libs/typescript/web/hosting/package.json': {
                            name: '@rasm/web-hosting',
                            description: 'Web hosting library',
                            imports: { '#/*': './*.ts', '#css-tree': { types: 'css-tree', default: 'css-tree/dist/csstree.esm' } },
                            exports: {
                                './server': { workerd: './server/worker.ts', default: './server/node.ts' },
                                './styles.css': './styles.css',
                                './package.json': './package.json',
                            },
                            publishConfig: {
                                imports: { '#/*': './dist/*.js', '#css-tree': { types: 'css-tree', default: 'css-tree/dist/csstree.esm' } },
                                exports: {
                                    './server': { workerd: './dist/server/worker.js', default: './dist/server/node.js' },
                                    './styles.css': './styles.css',
                                    './package.json': './package.json',
                                },
                            },
                        },
                        'libs/typescript/web/hosting/server/worker.ts': '',
                        'libs/typescript/web/hosting/server/node.ts': '',
                        'libs/typescript/web/hosting/styles.css': '',
                        'libs/typescript/web/hosting/tsconfig.json': {},
                        'libs/plugin/package.json': {
                            name: '@test/plugin',
                            description: 'Nx plugin package',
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
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });
});
