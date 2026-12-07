import { execFileSync } from 'node:child_process';
import { chmodSync, existsSync, readFileSync, statSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { execPath, env } from 'node:process';
import { pathToFileURL } from 'node:url';
import { FsTree } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { packageArchive } from '@rasm/nx/executors/package';
import { runCommands } from '@rasm/nx/executors/run';
import { install } from '@rasm/nx/install';
import { newest } from '@rasm/nx/newest';
import { paths } from '@rasm/nx/paths';
import { runtime } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/version-actions';
import { evaluate } from '@rasm/nx/worker';
import { it, versionActions as loadVersionActions } from '@rasm/testing/nx';
import { DateTime, Effect, Option, Schema, SemVer, Stream } from 'effect';
import { describe, expect } from 'vitest';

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
                'a/project.json': JSON.stringify({ name: 'a', targets: { check: { executor: 'nx:noop', options: { label: 'alpha' } } } }),
                'b/project.json': JSON.stringify({ name: 'b', targets: { check: { executor: 'nx:noop', options: { label: 'beta' } } } }),
            })
            .graph({});

        const single = await workspace.execute(batched, graph, 'a', 'check');
        const batchResults = await workspace.batch(batched, graph, ['a', 'b'], 'check');

        expect(single).toMatchObject({ success: true, task: 'a:check', result: { success: true, terminalOutput: 'a:alpha' } });
        expect(batchResults).toStrictEqual({
            'a:check': { success: true, terminalOutput: 'a:alpha' },
            'b:check': { success: true, terminalOutput: 'b:beta' },
        });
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
            workspace.context(graph, 'repo', 'run'),
        );

        expect([readFileSync(join(workspace.root, 'first.txt'), 'utf-8'), readFileSync(join(workspace.root, 'sub/second.txt'), 'utf-8')]).toStrictEqual(['base|one,--flag', 'scoped|two']);
    });
});

describe('package executor', () => {
    it('writes a deterministic zip preserving Unix executable mode, excluding .map and earlier archives', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'app/project.json': JSON.stringify({ name: 'app' }),
                'app/dist/bin.sh': '#!/bin/sh\necho hi\n',
                'app/dist/index.js': 'export const a = 1;\n',
                'app/dist/index.js.map': '{}',
                'out/stale.zip': 'old',
            })
            .graph({});
        chmodSync(join(workspace.root, 'app/dist/bin.sh'), 0o755);

        await packageArchive({ source: 'app/dist', outputPath: 'out/app.zip' }, workspace.context(graph, 'app', 'package'));

        const listing = execFileSync('unzip', ['-Z', '-1', join(workspace.root, 'out/app.zip')], { encoding: 'utf-8' })
            .trim()
            .split('\n');
        const modes = execFileSync('unzip', ['-Z', join(workspace.root, 'out/app.zip')], { encoding: 'utf-8' });

        expect([existsSync(join(workspace.root, 'out/stale.zip')), existsSync(join(workspace.root, 'out/app.zip'))]).toStrictEqual([false, true]);
        expect(listing).toStrictEqual(['bin.sh', 'index.js']);
        expect(modes).toMatch(/rwxr-xr-x.*bin\.sh/u);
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

        await runtime(
            install([
                [join(workspace.root, 'src/new.txt'), join(workspace.root, 'dest/new.txt')],
                [join(workspace.root, 'src/tool.sh'), join(workspace.root, 'dest/tool.sh')],
            ]),
        );

        expect([readFileSync(join(workspace.root, 'dest/new.txt'), 'utf-8'), readFileSync(join(workspace.root, 'dest/tool.sh'), 'utf-8'), statSync(join(workspace.root, 'dest/tool.sh')).mode & 0o777]).toStrictEqual(['fresh', '#!/bin/sh\necho v2\n', 0o755]);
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

        const first = await Effect.runPromise(evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs' }));
        const second = await Effect.runPromise(evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'b/config.mjs' }));

        expect(first).toStrictEqual({ label: 'a', value: 1, loaded: ['a/config.mjs', 'a/data.json'] });
        expect(second).toStrictEqual({ label: 'b', value: 2, loaded: ['b/config.mjs', 'b/data.json'] });
    });

    it('syncs parent process.env changes to pooled workers and isolates config env mutations across tasks', async ({ workspace, onTestFinished }) => {
        const previous = env['RASM_WORKER_SYNC_TEST'];
        onTestFinished(() => {
            if (previous === undefined) {
                delete env['RASM_WORKER_SYNC_TEST'];
            } else {
                env['RASM_WORKER_SYNC_TEST'] = previous;
            }
        });
        workspace.write({
            'env-worker.mjs': [
                'export function handle({ mutate }) {',
                "    const seen = process.env.RASM_WORKER_SYNC_TEST ?? 'unset';",
                "    const leaked = process.env.RASM_WORKER_LEAK_TEST ?? 'clean';",
                "    if (mutate) { process.env.RASM_WORKER_LEAK_TEST = 'leaked'; }",
                '    return { label: `${seen}:${leaked}`, value: 1 };',
                '}',
            ].join('\n'),
            'a/config.mjs': 'export default {};\n',
        });
        const worker = pathToFileURL(join(workspace.root, 'env-worker.mjs')).href;

        env['RASM_WORKER_SYNC_TEST'] = 'first';
        const first = await Effect.runPromise(evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs', task: { mutate: true } }));
        env['RASM_WORKER_SYNC_TEST'] = 'second';
        const second = await Effect.runPromise(evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs', task: { mutate: false } }));

        expect([first.label, second.label, env['RASM_WORKER_LEAK_TEST']]).toStrictEqual(['first:clean', 'second:clean', undefined]);
    });

    it('isolates module-level worker state across evaluations when fresh is true', async ({ workspace }) => {
        workspace.write({
            'stateful-worker.mjs': ['let count = 0;', 'export function handle() {', '    count += 1;', '    return { label: `call:${count}`, value: count };', '}'].join('\n'),
            'a/config.mjs': 'export default {};\n',
        });
        const worker = pathToFileURL(join(workspace.root, 'stateful-worker.mjs')).href;

        const firstFresh = await Effect.runPromise(evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs', fresh: true }));
        const secondFresh = await Effect.runPromise(evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs', fresh: true }));

        expect([firstFresh.value, secondFresh.value]).toStrictEqual([1, 1]);
    });

    it('evicts idle pooled workers when fresh jobs arrive after saturating worker capacity', async ({ workspace }) => {
        workspace.write({
            'saturated-worker.mjs': ['let count = 0;', 'export function handle() {', '    count += 1;', '    return { label: `call:${count}`, value: count };', '}'].join('\n'),
            'a/config.mjs': 'export default {};\n',
        });
        const worker = pathToFileURL(join(workspace.root, 'saturated-worker.mjs')).href;
        const capacity = Math.max(1, availableParallelism());
        const pooled = await Effect.runPromise(
            Effect.all(
                Array.from({ length: capacity + 4 }, () => evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs' })),
                { concurrency: 'unbounded' },
            ),
        );
        const fresh = await Effect.runPromise(
            Effect.all(
                Array.from({ length: capacity + 2 }, () => evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs', fresh: true })),
                { concurrency: 'unbounded' },
            ),
        );
        const resumed = await Effect.runPromise(Effect.all([evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs' }), evaluate({ worker, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs' })], { concurrency: 'unbounded' }));

        expect([pooled.length, fresh.map((entry) => entry.value), resumed.length]).toStrictEqual([capacity + 4, Array.from({ length: capacity + 2 }, () => 1), 2]);
    });

    it('bounds per-module reusable concurrency so a second module is never starved behind a burst of reusable jobs', async ({ workspace }) => {
        workspace.write({
            'slow-worker.mjs': ['export async function handle({ delay }) {', '    await new Promise((resolve) => setTimeout(resolve, delay));', "    return { label: 'slow', value: 1 };", '}'].join('\n'),
            'fast-worker.mjs': ['export function handle() {', "    return { label: 'fast', value: 2 };", '}'].join('\n'),
            'a/config.mjs': 'export default {};\n',
        });
        const slow = pathToFileURL(join(workspace.root, 'slow-worker.mjs')).href;
        const fast = pathToFileURL(join(workspace.root, 'fast-worker.mjs')).href;
        const order: string[] = [];
        const record = (label: string) =>
            Effect.sync(() => {
                order.push(label);
            });
        const slowJobs = Array.from({ length: 8 }, () => evaluate({ worker: slow, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs', task: { delay: 120 } }).pipe(Effect.andThen(record('slow'))));
        const fastJob = evaluate({ worker: fast, reply: Reply, workspaceRoot: workspace.root, file: 'a/config.mjs' }).pipe(Effect.andThen(record('fast')));
        await Effect.runPromise(Effect.all([...slowJobs, fastJob], { concurrency: 'unbounded' }));

        expect(order.indexOf('fast')).toBeLessThan(order.length - 1);
    });

    it('computes tsconfig extends chain inputs and codegen dependencies lazily, including nested project subfolders', async ({ workspace }) => {
        workspace.write({
            'tsconfig.base.json': '{ "compilerOptions": { "strict": true } }',
            'shared/tsconfig.shared.json': '{ "extends": "../tsconfig.base.json", "compilerOptions": { "target": "es2024" } }',
            'app/sub/tsconfig.json': '{ "extends": "../../shared/tsconfig.shared.json", "compilerOptions": { "jsx": "react-jsx" } }',
            'app/tsconfig.json': '{ "extends": "./sub/tsconfig.json" }',
            'app/sub/index.ts': 'export const s = 1;\n',
            'extra/helper.ts': 'export const h = 1;\n',
        });

        const plan = await Effect.runPromise(
            evaluate.configInputs({
                workspaceRoot: workspace.root,
                root: 'app',
                input: 'default',
                loaded: ['app/vite.config.ts', 'app/sub/index.ts', 'extra/helper.ts'],
                packages: ['vite'],
            }),
        );

        expect(plan.dependsOn).toStrictEqual(['codegen{,--*}', '^codegen{,--*}']);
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

describe(newest, () => {
    it('picks the highest release including valid newer prereleases while ignoring commit-hash and stale prereleases', () => {
        const current = parseVersion('1.0.0');
        const picked = newest(current, [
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
        readVersion: (text) => Schema.decodeEffect(Manifest)(text).pipe(Effect.map(({ version }) => version)),
        writeVersion: (text, next, file) => versionActions.requireStableSemver(next, file).pipe(Effect.map((stable) => text.replace(/"version":\s*"[^"]+"/u, `"version": "${stable}"`))),
    });

    it('reads and updates source manifests with typed options, stable semver validation, and safe defaults', async ({ workspace }) => {
        workspace.write({ 'pkg/custom.json': '{\n  "version": "1.0.0"\n}\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = {
            nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg', release: { version: { versionActionsOptions: { file: 'custom.json' } } } } } },
            dependencies: {},
        };
        const actions = await loadVersionActions(CustomActions, tree, graph, 'pkg');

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

    it('detects JSON formatting, resolves preserved dependency collections, and checks workspace path containment', () => {
        expect(['{\r\n  "a": 1\r\n}\r\n', '{\n\t"a": 1\n}\n', '{\n    \n  "a": 1\n}\n', '{}'].map(versionActions.detectJsonFormatting)).toStrictEqual([
            { insertSpaces: true, tabSize: 2, eol: '\r\n' },
            { insertSpaces: false, tabSize: 1, eol: '\n' },
            { insertSpaces: true, tabSize: 2, eol: '\n' },
            { insertSpaces: true, tabSize: 4, eol: '\n' },
        ]);
        expect([false, ['dependencies'] as const, true].map((setting) => [...versionActions.preservedDependencyCollections(setting)])).toStrictEqual([[], ['dependencies'], ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies']]);
        expect(['', 'a/b', '..foo', '../a', '/abs'].map(paths.isContained)).toStrictEqual([true, true, true, false, false]);
    });

    it('resolves existing multi-candidate manifests without init and refuses readVersion when no manifest is configured', async ({ workspace }) => {
        workspace.write({ 'pkg/second.json': '{ "version": "2.0.0" }\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = { nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg' } } }, dependencies: {} };
        const MultiActions = versionActions({
            manifests: ['first.json', 'second.json'],
            readVersion: (text) => Schema.decodeEffect(Manifest)(text).pipe(Effect.map(({ version }) => version)),
        });
        const EmptyActions = versionActions({
            manifests: null,
            readVersion: (text) => Schema.decodeEffect(Manifest)(text).pipe(Effect.map(({ version }) => version)),
        });
        const empty = await loadVersionActions(EmptyActions, tree, graph, 'pkg');
        const multi = new MultiActions(empty.releaseGroup, graph.nodes.pkg, empty.finalConfigForProject);

        await expect(multi.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ currentVersion: '2.0.0', manifestPath: 'pkg/second.json' });
        await expect(empty.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(/No manifest configured for pkg/u);
    });
});
