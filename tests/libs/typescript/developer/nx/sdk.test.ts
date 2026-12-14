import { chmodSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { execPath, env } from 'node:process';
import { pathToFileURL } from 'node:url';
import { DependencyType } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { evaluate } from '@rasm/nx/evaluate';
import { executor } from '@rasm/nx/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Plugin } from '@rasm/nx/plugin';
import { Release } from '@rasm/nx/release';
import { Runtime } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing/nx/workspace';
import { DateTime, Effect, Formatter, MutableRef, Option, Schema, SchemaTransformation, SemVer, Stream } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseVersion = (raw: string) => SemVer.parse(raw).pipe(Option.getSuccess, Option.getOrThrow);
const utc = (iso: string) => DateTime.makeUnsafe(iso);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('executor.batch', () => {
    const batched = executor.batch(
        Schema.Struct({
            label: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('default'))),
        }),
        (tasks) =>
            Stream.fromIterable(
                tasks.map(({ id, options, project }) => ({
                    task: id,
                    result: { success: true, terminalOutput: `${project.name}:${options.label}` },
                })),
            ),
    );

    it('runs both single-task calls and Nx batch TaskGraph calls through one stream implementation', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'a/project.json': Formatter.formatJson({ name: 'a', targets: { check: { executor: 'nx:noop', options: { label: 'alpha' } } } }),
                'b/project.json': Formatter.formatJson({ name: 'b', targets: { check: { executor: 'nx:noop', options: { label: 'beta' } } } }),
            })
            .graph({});

        const single = await workspace.execute(batched, { graph, project: 'a', target: 'check' });
        const batchResults = await workspace.batch(batched, { graph, projects: ['a', 'b'], target: 'check' });

        expect(single).toMatchObject({ success: true, task: 'a:check', result: { success: true, terminalOutput: 'a:alpha' } });
        expect(batchResults).toStrictEqual({
            'a:check': { success: true, terminalOutput: 'a:alpha' },
            'b:check': { success: true, terminalOutput: 'b:beta' },
        });
    });

    it('strips declared optionalKey and dryRun flags from __unparsed__ via static schema AST inspection while keeping unknown args', async ({ workspace }) => {
        const seen = MutableRef.make<readonly string[]>([]);
        const probed = executor(
            Schema.Struct({
                dryRun: executor.dryRun,
                outputMode: Schema.optionalKey(Schema.String),
                strictMode: Schema.optionalKey(Schema.Boolean),
            }),
            function* ({ __unparsed__ }) {
                yield* Effect.sync(() => {
                    MutableRef.set(seen, __unparsed__);
                });
            },
        );
        const graph = await workspace.write({ 'a/project.json': '{ "name": "a", "targets": { "check": { "executor": "nx:noop" } } }' }).graph({});

        await probed({ __unparsed__: ['--dry-run', '--output-mode', 'json', '--strict-mode=true', '--keep-me', 'extra'] }, workspace.context({ graph, project: 'a', target: 'check' }));

        expect(MutableRef.get(seen)).toStrictEqual(['--keep-me', 'extra']);
    });
});

describe('run executor', () => {
    it('runs commands serially or in parallel with per-command cwd, env, and argument forwarding', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "nx": {} }',
                'sub/keep.txt': '',
                'tools/record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], `${process.env.TAG ?? ''}|${process.argv.slice(3).join(',')}`);\n",
            })
            .graph({});

        await runCommands(
            {
                commands: [[execPath, join(workspace.root, 'tools/record.mjs'), 'first.txt', 'one'], { command: [execPath, join(workspace.root, 'tools/record.mjs'), 'second.txt', 'two'], cwd: 'sub', env: { TAG: 'scoped' }, forwardAllArgs: false }],
                env: { TAG: 'base' },
                parallel: true,
                __unparsed__: ['--flag'],
            },
            workspace.context({ graph, project: 'repo', target: 'run' }),
        );

        expect([readFileSync(join(workspace.root, 'first.txt'), 'utf-8'), readFileSync(join(workspace.root, 'sub/second.txt'), 'utf-8')]).toStrictEqual(['base|one,--flag', 'scoped|two']);
    });
});

describe('install helper', () => {
    it('stages new files and atomically swaps existing destinations while preserving permissions', async ({ workspace }) => {
        workspace.write({
            'src/new.txt': 'fresh',
            'src/tool.sh': '#!/bin/sh\necho v2\n',
            'dest/tool.sh': '#!/bin/sh\necho v1\n',
        });
        chmodSync(join(workspace.root, 'src/tool.sh'), 0o755);

        await Runtime(
            install([
                [join(workspace.root, 'src/new.txt'), join(workspace.root, 'dest/new.txt')],
                [join(workspace.root, 'src/tool.sh'), join(workspace.root, 'dest/tool.sh')],
            ]),
        );

        expect([readFileSync(join(workspace.root, 'dest/new.txt'), 'utf-8'), readFileSync(join(workspace.root, 'dest/tool.sh'), 'utf-8'), statSync(join(workspace.root, 'dest/tool.sh')).mode & 0o777]).toStrictEqual(['fresh', '#!/bin/sh\necho v2\n', 0o755]);
    });

    it('reads zip archive members directly and fails on missing members', async ({ workspace }) => {
        await workspace.zip('bundle.zip', { 'nested/info.txt': 'hello-zip' });
        const archive = join(workspace.root, 'bundle.zip');

        const content = await Runtime(ZipArchive.read(archive, 'nested/info.txt'));

        expect(new TextDecoder().decode(content)).toBe('hello-zip');
        await expect(Runtime(ZipArchive.read(archive, 'missing.txt'))).rejects.toThrow(/missing\.txt/u);
    });
});

describe('worker evaluate pool', () => {
    const Reply = Schema.Struct({
        label: Schema.String,
        value: Schema.Int,
    });

    it('reuses workers across evaluations without bleeding dynamic JSON imports between configs', async ({ workspace }) => {
        workspace.write({
            'worker.mjs': ["import { pathToFileURL } from 'node:url';", 'export async function handle({ entry }) {', '    const mod = await import(pathToFileURL(entry).href);', '    return mod.default();', '}'].join('\n'),
            'a/data.json': '{ "value": 1 }',
            'a/config.mjs': [
                "import { pathToFileURL } from 'node:url';",
                "import { join } from 'node:path';",
                'export default async () => {',
                "    const { default: data } = await import(pathToFileURL(join(import.meta.dirname, 'data.json')).href, { with: { type: 'json' } });",
                "    return { label: 'a', value: data.value };",
                '};',
            ].join('\n'),
            'b/data.json': '{ "value": 2 }',
            'b/config.mjs': [
                "import { pathToFileURL } from 'node:url';",
                "import { join } from 'node:path';",
                'export default async () => {',
                "    const { default: data } = await import(pathToFileURL(join(import.meta.dirname, 'data.json')).href, { with: { type: 'json' } });",
                "    return { label: 'b', value: data.value };",
                '};',
            ].join('\n'),
        });
        const worker = pathToFileURL(join(workspace.root, 'worker.mjs')).href;

        const first = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' } }));
        const second = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'b/config.mjs' } }));

        expect(first).toStrictEqual({ label: 'a', value: 1, loaded: ['a/config.mjs', 'a/data.json'] });
        expect(second).toStrictEqual({ label: 'b', value: 2, loaded: ['b/config.mjs', 'b/data.json'] });
    });

    it('reevaluates the same pooled ESM entry on an environment change and isolates its mutations', async ({ workspace, onTestFinished }) => {
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write({
            'env-worker.mjs': [
                "import { pathToFileURL } from 'node:url';",
                'export async function handle({ entry, mutate }) {',
                '    const { default: seen } = await import(pathToFileURL(entry).href);',
                "    const leaked = process.env.RASM_WORKER_LEAK_TEST ?? 'clean';",
                "    if (mutate) { process.env.RASM_WORKER_LEAK_TEST = 'leaked'; }",
                '    return { label: `${seen}:${leaked}`, value: 1 };',
                '}',
            ].join('\n'),
            'a/#100% ready.mjs': "export default process.env.RASM_WORKER_SYNC_TEST ?? 'unset';",
        });
        const worker = pathToFileURL(join(workspace.root, 'env-worker.mjs')).href;

        vi.stubEnv('RASM_WORKER_SYNC_TEST', 'first');
        const source = { workspaceRoot: workspace.root, file: 'a/#100% ready.mjs' };
        const first = await Effect.runPromise(evaluate({ worker, reply: Reply, source, task: { mutate: true } }));
        vi.stubEnv('RASM_WORKER_SYNC_TEST', 'second');
        const second = await Effect.runPromise(evaluate({ worker, reply: Reply, source, task: { mutate: false } }));

        expect([first.label, second.label, env['RASM_WORKER_LEAK_TEST']]).toStrictEqual(['first:clean', 'second:clean', undefined]);
    });

    it('isolates module-level worker state across evaluations when fresh is true', async ({ workspace }) => {
        workspace.write({
            'stateful-worker.mjs': ['let count = 0;', 'export function handle() {', '    count += 1;', '    return { label: `call:${count}`, value: count };', '}'].join('\n'),
            'a/config.mjs': 'export default {};\n',
        });
        const worker = pathToFileURL(join(workspace.root, 'stateful-worker.mjs')).href;

        const firstFresh = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' }, fresh: true }));
        const secondFresh = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' }, fresh: true }));

        expect([firstFresh.value, secondFresh.value]).toStrictEqual([1, 1]);
    });

    it('includes nested tsconfig extends-chain inputs and the projects that own codegen dependencies', ({ workspace }) => {
        workspace.write({
            'tsconfig.base.json': '{ "compilerOptions": { "strict": true } }',
            'shared/tsconfig.shared.json': '{ "extends": "../tsconfig.base.json", "compilerOptions": { "target": "es2024" } }',
            'app/sub/tsconfig.json': '{ "extends": "../../shared/tsconfig.shared.json", "compilerOptions": { "jsx": "react-jsx" } }',
            'app/tsconfig.json': '{ "extends": "./sub/tsconfig.json" }',
            'app/sub/index.ts': 'export const s = 1;\n',
            'extra/helper.ts': 'export const h = 1;\n',
        });

        const plan = Plugin.configInputs({
            workspaceRoot: workspace.root,
            root: 'app',
            input: 'default',
            loaded: ['app/vite.config.ts', 'app/sub/index.ts', 'extra/helper.ts'],
            packages: ['vite'],
            codegen: 'codegen',
        });

        expect(plan.dependsOn).toStrictEqual(['codegen', '^codegen']);
        expect(plan.inputs).toContain('{workspaceRoot}/extra/helper.ts');
        expect(plan.inputs).toContain('{workspaceRoot}/app/sub/index.ts');
        expect(plan.inputs).toContainEqual({ json: '{workspaceRoot}/app/sub/tsconfig.json', fields: ['compilerOptions'] });
        expect(plan.inputs).toStrictEqual(expect.arrayContaining([{ json: '{workspaceRoot}/shared/tsconfig.shared.json', fields: ['compilerOptions'] }, { dependentTasksOutputFiles: '**/*', transitive: true }, { externalDependencies: ['vite'] }]));
    });
});

describe(versionActions.updateLocks, () => {
    it('updates matching lockfiles and returns only those whose content changed, honoring dryRun and skipLockFileUpdate', async ({ workspace }) => {
        workspace.write({
            'nx.json': '{}',
            'a/tool.lock': 'v1',
            'b/tool.lock': 'v2',
            'tools/bump.mjs': "import { readFileSync, writeFileSync } from 'node:fs';\n\nif (readFileSync('tool.lock', 'utf-8') === 'v1') { writeFileSync('tool.lock', 'v2'); }\n",
        });
        const hook = versionActions.updateLocks('tool.lock', [execPath, join(workspace.root, 'tools/bump.mjs')]);

        const dry = await hook(workspace.root, { dryRun: true });
        const skipped = await hook(workspace.root, { dryRun: false, rootVersionActionsOptions: { skipLockFileUpdate: true } });
        const applied = await hook(workspace.root, { dryRun: false });

        expect(dry).toStrictEqual({ changedFiles: [], deletedFiles: [] });
        expect(skipped).toStrictEqual({ changedFiles: [], deletedFiles: [] });
        expect(applied).toStrictEqual({ changedFiles: ['a/tool.lock'], deletedFiles: [] });
    });
});

describe('selectNewest', () => {
    it('picks the highest release including valid newer prereleases while ignoring commit-hash and stale prereleases', () => {
        const current = parseVersion('1.0.0');
        const picked = Release.selectNewest(current, [
            { version: parseVersion('1.0.0'), published: utc('2026-06-01T00:00:00Z') },
            { version: parseVersion('1.1.0-g1a2b3c4'), published: utc('2026-07-01T00:00:00Z') },
            { version: parseVersion('1.2.0-alpha.1'), published: utc('2026-05-01T00:00:00Z') },
            { version: parseVersion('1.1.0-rc.1'), published: utc('2026-06-15T00:00:00Z') },
            { version: parseVersion('1.0.5'), published: utc('2026-06-10T00:00:00Z') },
        ]);

        expect(Option.map(picked, ({ version }) => SemVer.format(version))).toStrictEqual(Option.some('1.1.0-rc.1'));
    });
});

describe(versionActions, () => {
    const Manifest = Schema.fromJsonString(Schema.Struct({ version: Schema.NonEmptyString }));
    const Options = Schema.Struct({ file: Schema.optionalKey(Schema.NonEmptyString) });

    const CustomActions = versionActions({
        options: Options,
        manifests: (_actions, { file = 'manifest.json' }) => [file],
        decode: ({ text }) => Schema.decodeEffect(Manifest)(text),
    })({
        readVersion: ({ manifest }) => Effect.succeed(manifest.version),
        writeVersion: ({ text, file }, next) => versionActions.requireStableSemver(next, file).pipe(Effect.map((stable) => text.replace(/"version":\s*"[^"]+"/u, `"version": "${stable}"`))),
    });

    it('reads and updates source manifests with typed options, stable semver validation, and safe defaults', async ({ workspace }) => {
        workspace.write({ 'pkg/custom.json': '{\n  "version": "1.0.0"\n}\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = {
            nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg', release: { version: { versionActionsOptions: { file: 'custom.json' } } } } } },
            dependencies: {},
        };
        const actions = await Workspace.versionActions(CustomActions, { tree, graph, project: 'pkg' });

        const source = await actions.readCurrentVersionFromSourceManifest(tree);
        const logs = await actions.updateProjectVersion(tree, '1.2.0');
        const noOp = await actions.updateProjectVersion(tree, '1.2.0');
        const defaults = await Promise.all([actions.readCurrentVersionFromRegistry(tree, {}), actions.readDependencies(tree, graph), actions.readCurrentVersionOfDependency(tree, graph, 'other'), actions.updateProjectDependencies(tree, graph, {})]);

        expect({ exclude: actions.excludeManifestsFromFormatting, manifests: actions.validManifestFilenames, source, logs, noOp, written: tree.read('pkg/custom.json', 'utf-8') }).toStrictEqual({
            exclude: true,
            manifests: ['custom.json'],
            source: { currentVersion: '1.0.0', manifestPath: 'pkg/custom.json' },
            logs: ['Updated pkg/custom.json'],
            noOp: [],
            written: '{\n  "version": "1.2.0"\n}\n',
        });
        expect(defaults).toStrictEqual([null, [], { currentVersion: null, dependencyCollection: null }, []]);
        await expect(actions.updateProjectVersion(tree, '1.2.1-beta.1')).rejects.toThrow(/major\.minor\.patch/u);
    });

    it('resolves preserved dependency collections and checks workspace path containment', () => {
        expect([false, ['dependencies'] as const, true].map((setting) => [...versionActions.preservedDependencyCollections(setting)])).toStrictEqual([[], ['dependencies'], ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies']]);
        expect(['', 'a/b', '..foo', '../a', '/abs'].map(NxWorkspace.isContained)).toStrictEqual([true, true, true, false, false]);
    });

    it('resolves existing multi-candidate manifests without init and refuses readVersion when no manifest is configured', async ({ workspace }) => {
        workspace.write({ 'pkg/second.json': '{ "version": "2.0.0" }\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = { nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg' } } }, dependencies: {} };
        const MultiActions = versionActions({
            options: Schema.Struct({}),
            manifests: ['first.json', 'second.json'],
            decode: ({ text }) => Schema.decodeEffect(Manifest)(text),
        })({ readVersion: ({ manifest }) => Effect.succeed(manifest.version) });
        const EmptyActions = versionActions({
            options: Schema.Struct({}),
            manifests: null,
            decode: ({ text }) => Schema.decodeEffect(Manifest)(text),
        })({ readVersion: ({ manifest }) => Effect.succeed(manifest.version) });
        const empty = await Workspace.versionActions(EmptyActions, { tree, graph, project: 'pkg' });
        const multi = new MultiActions(empty.releaseGroup, graph.nodes.pkg, empty.finalConfigForProject);

        await expect(multi.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ currentVersion: '2.0.0', manifestPath: 'pkg/second.json' });
        await expect(empty.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(/No manifest configured for pkg/u);
    });

    it('delegates omitted readDependencies to super, supports writeVersion without readVersion, and decodes versionActionsOptions once per instance', async ({ workspace }) => {
        workspace.write({ 'pkg/manifest.json': '{ "version": "1.0.0" }\n', 'dep/manifest.json': '{ "version": "1.0.0" }\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = {
            nodes: {
                pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg', release: { version: { versionActionsOptions: { file: 'manifest.json' } } } } },
                dep: { name: 'dep', type: 'lib' as const, data: { root: 'dep' } },
            },
            dependencies: { pkg: [{ source: 'pkg', target: 'dep', type: DependencyType.static }], dep: [] },
        };
        const decodes = MutableRef.make(0);
        const CountedFile = Schema.NonEmptyString.pipe(
            Schema.decodeTo(
                Schema.NonEmptyString,
                SchemaTransformation.transform({
                    decode: (value) => {
                        MutableRef.incrementAndGet(decodes);
                        return value;
                    },
                    encode: (value) => value,
                }),
            ),
        );
        const WriteOnlyActions = versionActions({
            options: Schema.Struct({ file: Schema.optionalKey(CountedFile) }),
            manifests: (_actions, { file = 'manifest.json' }) => [file],
            decode: ({ text }) => Schema.decodeEffect(Manifest)(text),
        })({
            writeVersion: ({ text }, next) => Effect.succeed(text.replace(/"version":\s*"[^"]+"/u, `"version": "${next}"`)),
        });
        const actions = await Workspace.versionActions(WriteOnlyActions, { tree, graph, project: 'pkg' });

        const dependencies = await actions.readDependencies(tree, graph);
        const logs = await actions.updateProjectVersion(tree, '2.0.0');
        const source = await actions.readCurrentVersionFromSourceManifest(tree);

        expect({ dependencies, logs, source, written: tree.read('pkg/manifest.json', 'utf-8'), decodes: MutableRef.get(decodes) }).toStrictEqual({
            dependencies: [{ source: 'pkg', target: 'dep', type: DependencyType.static }],
            logs: ['Updated pkg/manifest.json'],
            source: null,
            written: '{ "version": "2.0.0" }\n',
            decodes: 1,
        });
    });
});
