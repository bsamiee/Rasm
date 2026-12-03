import { basename, dirname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { within } from '@rasm/nx/files';
import { type Anchor, parsed, required } from '@rasm/nx/inference';
import { NxError, request } from '@rasm/nx/runtime';
import { imported } from '@rasm/nx/worker';
import { Array, Cause, Effect, Glob, Option, Record, Schema } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import type { Vite } from 'vitest/node';
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENSIONS = '{js,mjs,ts,cjs,mts,cts}';
const SUITE = Glob.make(`vitest.config.${EXTENSIONS}`);
const ATTACHMENTS = 'attachments';
const MANIFEST = 'package.json';
const WORKER = fileURLToPath(import.meta.resolve('#/worker'));

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.TaggedUnion({
    Plain: { dependencies: Schema.Array(Schema.String) },
    Suite: {
        root: Schema.String,
        attachmentsDir: Schema.String,
        reports: Schema.Array(Schema.String),
        triggers: Schema.Array(Schema.String),
        listed: Schema.Boolean,
        includesAllProjects: Schema.Boolean,
        dependencies: Schema.Array(Schema.String),
        projects: Schema.Array(Schema.Struct({ project: Schema.String, base: Schema.String, setup: Schema.Array(Schema.String), written: Schema.Array(Schema.String), providers: Schema.Array(Schema.String) })),
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const primed = () => ({ ...env, TEST: 'true', VITEST: 'true', NODE_ENV: env['NODE_ENV'] ?? 'test' });

const surveyed = Effect.fnUntraced(function* ({ workspaceRoot, holds }: Anchor, file: string, { root, attachmentsDir, reports, triggers, listed, includesAllProjects, dependencies, projects }: typeof Loaded.cases.Suite.Type) {
    const entry = join(workspaceRoot, file);
    const local = (at: string) => normalizePath(relative(workspaceRoot, at));
    const workspaces = buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at)));
    const probes = yield* Effect.forEach(
        projects,
        Effect.fnUntraced(function* ({ project, base, setup, written, providers }) {
            const home = posix.join(local(base), '.');
            const folders = listed ? ancestorDirectories(posix.join(home, MANIFEST)) : [posix.dirname(file)];
            const owner = Array.findFirst(folders, holds);
            yield* Effect.when(new Cause.UnknownError(base, `${file} declares a project under ${local(base)}, which no project root holds`), Effect.succeed(listed && Option.isNone(owner)));
            return Option.map(owner, (at) => ({ owner: at, home, project, folders, setup: setup.map(local).filter(within), written, providers }));
        }),
    ).pipe(Effect.map(Array.getSomes));
    const selectable = Array.dedupe(probes.map(({ project }) => project));
    const depended = Array.dedupe(dependencies.map(local)).filter(within);
    const vite = yield* imported<typeof Vite>('vite', entry);
    const imports = yield* parsed(vite.parseSync, workspaceRoot, depended);
    const { installed } = yield* required([['vitest', entry], ['vite', entry], ...imports]);
    const grouped = Array.groupBy(probes, ({ owner }) => owner);
    const homes = new Map(Record.keys(grouped).flatMap((owner) => (owner === '.' ? [] : [[owner, owner] as const])));
    const suites = yield* Effect.forEach(
        Record.toEntries(grouped),
        Effect.fnUntraced(function* ([owner, group]) {
            const selected = Array.dedupe(group.map(({ project }) => project));
            const held = new Set(depended.filter((at) => (findProjectForPath(at, homes) ?? owner) === owner));
            const { packages } = yield* required(imports.filter(([, from]) => held.has(local(from))));
            return {
                root: owner,
                projects: includesAllProjects && selected.length === selectable.length ? [] : selected,
                setup: Array.dedupe(group.flatMap(({ setup }) => setup)).filter((at) => posix.dirname(at) !== owner),
                providers: Array.dedupe(group.flatMap(({ providers }) => providers)),
                written: Array.dedupe(group.flatMap(({ written }) => written).map((at) => local(resolve(root, at)))),
                loaded: [...[...held].filter((at) => posix.dirname(at) !== owner), ...Array.dedupe(group.map(({ home }) => home)).flatMap((at) => (at !== owner && within(at) ? [posix.join(at, '**/*')] : []))],
                packages,
            };
        }),
    );
    return {
        suites,
        installed,
        triggers: triggers.map((glob) => posix.join('{workspaceRoot}', isAbsolute(glob) ? local(glob) : glob)),
        shared: Array.dedupe([attachmentsDir, ...reports].map((at) => local(resolve(root, at)))),
        sources: Array.dedupe([...depended, MANIFEST, 'pnpm-workspace.yaml', 'lerna.json', ...(listed ? workspaces.positive : []), ...[dirname(file), ...probes.flatMap(({ folders }) => folders)].flatMap((at) => [posix.join(at, MANIFEST), posix.join(at, 'project.json')])]),
    };
});

const read = (anchor: Anchor, file: string, outputPath: string | undefined) => {
    const entry = join(anchor.workspaceRoot, file);
    const workerData = { file, entry, name: plugin.name, suite: Glob.match(SUITE, basename(file)), ...(outputPath !== undefined && { attachmentsDir: join(anchor.workspaceRoot, outputPath, ATTACHMENTS) }) };
    return request(
        Effect.sync(() => new Worker(WORKER, { workerData, env: primed() })),
        Loaded,
        NxError.of({ _tag: 'Failed', step: 'vitest load' }, file),
    ).pipe(
        Effect.flatMap(
            Loaded.match({
                Plain: ({ dependencies }): ReturnType<typeof surveyed> => Effect.map(required([['vite', entry]]), ({ installed }) => ({ suites: [], installed, triggers: [], shared: [], sources: dependencies.map((at) => normalizePath(relative(anchor.workspaceRoot, at))).filter(within) })),
                Suite: (suite) => surveyed(anchor, file, suite),
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ATTACHMENTS, EXTENSIONS, primed, read, SUITE };
