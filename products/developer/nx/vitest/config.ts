import { createRequire } from 'node:module';
import { basename, dirname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { above, type Anchor, owned, parsed, required, within } from '@rasm/nx/inference';
import { NxError, request } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Glob, Option, Predicate, Record, Schema } from 'effect';
import type { Vite } from 'vitest/node';
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENSIONS = '{js,mjs,ts,cjs,mts,cts}';
const SUITE = Glob.make(`vitest.config.${EXTENSIONS}`);
const MODE = { TEST: 'true', VITEST: 'true', NODE_ENV: 'test' } as const;
const ATTACHMENTS = 'attachments';
const WORKER = fileURLToPath(import.meta.resolve('#/worker'));

// --- [MODELS] --------------------------------------------------------------------------

const Surveyed = Schema.TaggedUnion({
    Plain: { dependencies: Schema.Array(Schema.String) },
    Suite: {
        root: Schema.String,
        attachmentsDir: Schema.String,
        reports: Schema.Array(Schema.String),
        triggers: Schema.Array(Schema.String),
        listed: Schema.Boolean,
        dependencies: Schema.Array(Schema.String),
        projects: Schema.Array(Schema.Struct({ project: Schema.String, base: Schema.String, setup: Schema.Array(Schema.String), written: Schema.Array(Schema.String), providers: Schema.Array(Schema.String) })),
    },
}).annotate({
    description:
        'What the worker read from a Vite or Vitest config under the TEST, VITEST, and NODE_ENV values vitest sets: the files a Vite config stating no test block loaded, or the resolved Vitest root, attachments folder, reporter outputs, added rerun triggers, whether it lists projects, the files its load read, and each project it declares with its root, setup files, browser output folders, and browser providers',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const loaded = <A>(file: string, entry: string, specifier: string) => Effect.tryPromise({ try: (): Promise<A> => import(pathToFileURL(createRequire(entry).resolve(specifier)).href), catch: (cause) => new Cause.UnknownError(cause, `${file} resolves no ${specifier}`) });

const surveyed = Effect.fnUntraced(function* ({ workspaceRoot, holds }: Anchor, file: string, { root, attachmentsDir, reports, triggers, listed, dependencies, projects }: typeof Surveyed.cases.Suite.Type) {
    const entry = join(workspaceRoot, file);
    const local = (at: string) => normalizePath(relative(workspaceRoot, at));
    const workspaces = buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at)));
    const probes = yield* Effect.forEach(
        projects,
        Effect.fnUntraced(function* ({ project, base, setup, written, providers }) {
            const home = listed ? posix.join(local(base), '.') : dirname(file);
            const folders = listed ? above(home) : [home];
            const owner = Array.findFirst(folders, holds);
            yield* Effect.when(new Cause.UnknownError(base, `${file} declares a project under ${local(base)}, which no project root holds`), Effect.succeed(listed && Option.isNone(owner)));
            return Option.map(owner, (at) => ({ owner: at, home, project, folders, setup: setup.map(local).filter(within), written, providers }));
        }),
    ).pipe(Effect.map(Array.getSomes));
    const selectable = Array.dedupe(probes.map(({ project }) => project));
    const depended = Array.dedupe(dependencies.map(local)).filter(within);
    const vite = yield* loaded<typeof Vite>(file, entry, 'vite');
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
                projects: selected.length === selectable.length ? [] : selected,
                setup: Array.dedupe(group.flatMap(({ setup }) => setup)).filter(Predicate.not(owned(owner))),
                providers: Array.dedupe(group.flatMap(({ providers }) => providers)),
                written: Array.dedupe(group.flatMap(({ written }) => written).map((at) => local(resolve(root, at)))),
                loaded: [...held, ...Array.dedupe(group.map(({ home }) => home)).flatMap((at) => (at === owner ? [] : [posix.join(at, '**/*')]))],
                packages,
            };
        }),
    );
    return {
        suites,
        installed,
        triggers: triggers.map((glob) => posix.join('{workspaceRoot}', isAbsolute(glob) ? local(glob) : glob)),
        shared: Array.dedupe([attachmentsDir, ...reports].map((at) => local(resolve(root, at)))),
        sources: Array.dedupe([...depended, 'package.json', 'pnpm-workspace.yaml', 'lerna.json', ...(listed ? workspaces.positive : []), ...[dirname(file), ...probes.flatMap(({ folders }) => folders)].flatMap((at) => [posix.join(at, 'package.json'), posix.join(at, 'project.json')])]),
    };
});

const read = (anchor: Anchor, file: string, outputPath: string | undefined) => {
    const entry = join(anchor.workspaceRoot, file);
    const workerData = { file, entry, name: plugin.name, suite: Glob.match(SUITE, basename(file)), ...(outputPath !== undefined && { attachmentsDir: join(anchor.workspaceRoot, outputPath, ATTACHMENTS) }) };
    return request(
        Effect.sync(() => new Worker(WORKER, { workerData, env: { ...env, ...MODE, NODE_ENV: env['NODE_ENV'] ?? MODE.NODE_ENV } })),
        Surveyed,
        NxError.of({ _tag: 'Unloaded', tool: 'vitest' }, file),
    ).pipe(
        Effect.flatMap(
            Surveyed.match({
                Plain: ({ dependencies }): ReturnType<typeof surveyed> => Effect.map(required([['vite', entry]]), ({ installed }) => ({ suites: [], installed, triggers: [], shared: [], sources: dependencies.map((at) => normalizePath(relative(anchor.workspaceRoot, at))).filter(within) })),
                Suite: (suite) => surveyed(anchor, file, suite),
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ATTACHMENTS, EXTENSIONS, loaded, MODE, read, SUITE };
