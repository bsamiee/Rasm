import { dirname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { within } from '@rasm/nx/files';
import { type Anchor, parsed, required } from '@rasm/nx/inference';
import { request } from '@rasm/nx/runtime';
import { imported } from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Record, Result, Schema, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import type { Vite } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.Struct({
    loaded: Schema.Array(Schema.Tuple([Schema.String, Schema.String, Schema.String])),
    dependencies: Schema.Array(Schema.String),
    suite: Schema.Struct({
        root: Schema.String,
        attachmentsDir: Schema.String,
        reports: Schema.Array(Schema.String),
        triggers: Schema.Array(Schema.String),
        listed: Schema.Boolean,
        projects: Schema.Array(Schema.Struct({ project: Schema.String, base: Schema.String, setup: Schema.Array(Schema.String), written: Schema.Array(Schema.String), providers: Schema.Array(Schema.String) })),
    }).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ workspaceRoot, holds }: Anchor, file: string, attachmentsDir: string | undefined) {
    const entry = join(workspaceRoot, file);
    const local = (at: string) => normalizePath(relative(workspaceRoot, at));
    const workerData = { entry, ...(attachmentsDir !== undefined && { attachmentsDir: join(workspaceRoot, attachmentsDir) }) };
    const start = Effect.sync(() => new Worker(new URL(import.meta.resolve('#/worker')), { workerData, env: { NODE_ENV: 'test', ...env, TEST: 'true', VITEST: 'true' } }));
    const { loaded, dependencies, suite } = yield* request(start, Loaded, file);
    const modules = Array.filterMap(loaded, ([url]) => Result.try(() => fileURLToPath(url)));
    const depended = Array.dedupe([...dependencies, ...modules].map(local)).filter(within);
    if (suite === undefined) {
        const { installed } = yield* required([['vite', entry]]);
        return { suites: [], installed, triggers: [], shared: [], sources: depended };
    }
    const probes = yield* Effect.forEach(suite.projects, ({ project, base, setup, written, providers }) => {
        const home = posix.join(local(base), '.');
        const folders = suite.listed ? ancestorDirectories(posix.join(home, 'package.json')) : [posix.dirname(file)];
        return Option.match(Array.findFirst(folders, holds), {
            onNone: () => (suite.listed ? new Cause.UnknownError(base, `${file} declares a project under ${local(base)}, which no project root holds`) : Effect.succeed([])),
            onSome: (owner) => Effect.succeed([{ owner, home, project, folders, setup: setup.map(local).filter(within), written, providers }]),
        });
    }).pipe(Effect.map(Array.flatten));
    const vite = yield* imported<typeof Vite>('vite', entry);
    const imports = yield* parsed(vite.parseSync, workspaceRoot, depended);
    const { installed } = yield* required([['vitest', entry], ['vite', entry], ...imports]);
    const grouped = Array.groupBy(probes, Struct.get('owner'));
    const homes = new Map(Record.keys(grouped).flatMap((owner) => (owner === '.' ? [] : [[owner, owner] as const])));
    const suites = yield* Effect.forEach(
        Record.toEntries(grouped),
        Effect.fnUntraced(function* ([owner, group]) {
            const held = new Set(depended.filter((at) => (findProjectForPath(at, homes) ?? owner) === owner));
            const { packages } = yield* required(imports.filter(([, from]) => held.has(local(from))));
            return {
                root: owner,
                projects: Array.dedupe(group.map(Struct.get('project'))),
                setup: Array.dedupe(group.flatMap(Struct.get('setup'))).filter((at) => posix.dirname(at) !== owner),
                providers: Array.dedupe(group.flatMap(Struct.get('providers'))),
                written: Array.dedupe(group.flatMap(Struct.get('written')).map((at) => local(resolve(suite.root, at)))),
                loaded: [...[...held].filter((at) => posix.dirname(at) !== owner), ...Array.dedupe(group.map(Struct.get('home'))).flatMap((at) => (at !== owner && within(at) ? [posix.join(at, '**/*')] : []))],
                packages,
            };
        }),
    );
    const workspaces = suite.listed ? buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive : [];
    const manifests = ['.', dirname(file), ...probes.flatMap(Struct.get('folders'))].flatMap((at) => [posix.join(at, 'package.json'), posix.join(at, 'project.json')]);
    return {
        suites,
        installed,
        triggers: suite.triggers.map((glob) => posix.join('{workspaceRoot}', isAbsolute(glob) ? local(glob) : glob)),
        shared: Array.dedupe([suite.attachmentsDir, ...suite.reports].map((at) => local(resolve(suite.root, at)))),
        sources: Array.dedupe([...depended, 'pnpm-workspace.yaml', 'lerna.json', ...workspaces, ...manifests]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
