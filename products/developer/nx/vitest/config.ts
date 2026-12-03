import { dirname, isAbsolute, join, posix, relative } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { normalizePath, readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, findProjectForPath, type PackageJson } from '@nx/devkit/internal';
import { inside, within } from '@rasm/nx/files';
import { parsed, required } from '@rasm/nx/inference';
import { request } from '@rasm/nx/runtime';
import { imported } from '@rasm/nx/worker';
import { Array, Cause, Effect, Record, Result, Schema, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import type { Vite } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.Struct({
    loaded: Schema.Array(Schema.Tuple([Schema.String, Schema.String, Schema.String])),
    dependencies: Schema.Array(Schema.String),
    suite: Schema.Struct({
        attachmentsDir: Schema.String,
        reports: Schema.Array(Schema.String),
        triggers: Schema.Array(Schema.String),
        listed: Schema.Boolean,
        projects: Schema.Array(Schema.Struct({ project: Schema.String, base: Schema.String, setup: Schema.Array(Schema.String), written: Schema.Array(Schema.String), providers: Schema.Array(Schema.String) })),
    }).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ workspaceRoot, holds }: { readonly workspaceRoot: string; readonly holds: (root: string) => boolean }, file: string, outputPath: string | undefined) {
    const entry = join(workspaceRoot, file);
    const local = (at: string) => normalizePath(relative(workspaceRoot, at));
    const start = Effect.sync(() => new Worker(new URL(import.meta.resolve('#/worker')), { workerData: entry, env: { NODE_ENV: 'test', ...env, TEST: 'true', VITEST: 'true' } }));
    const { loaded, dependencies, suite } = yield* request(start, Loaded, file);
    const modules = Array.filterMap(loaded, ([url]) => Result.try(() => fileURLToPath(url)));
    const depended = Array.dedupe([...dependencies, ...modules].map(local)).filter(within);
    if (suite === undefined) {
        const { installed } = yield* required([['vite', entry]]);
        return { suites: [], installed, sources: depended };
    }
    const projects = yield* Effect.forEach(suite.listed || holds(dirname(file)) ? suite.projects : [], ({ base, ...project }) => {
        const home = posix.join(local(base), '.');
        const folders = suite.listed ? ancestorDirectories(posix.join(home, 'package.json')) : [dirname(file)];
        const owner = Effect.fromOption(Array.findFirst(folders, holds), () => new Cause.UnknownError(base, `${file} declares a project under ${local(base)}, which no project root holds`));
        return Effect.map(owner, (root) => ({ ...project, root, home, folders, setup: project.setup.map(local).filter(within) }));
    });
    const vite = yield* imported<typeof Vite>('vite', entry);
    const imports = yield* parsed(vite.parseSync, workspaceRoot, depended);
    const { installed } = yield* required([['vitest', entry], ['vite', entry], ...imports]);
    const grouped = Array.groupBy(projects, Struct.get('root'));
    const shared = Record.size(grouped) === 1 ? [...(outputPath === undefined ? [suite.attachmentsDir] : []), ...suite.reports] : [];
    const triggers = suite.triggers.map((glob) => (isAbsolute(glob) ? local(glob) : glob)).filter(inside('.'));
    const roots = new Map(Array.filterMap(Record.keys(grouped), (root) => (inside(root)(file) ? Result.failVoid : Result.succeed([root, root] as const))));
    const suites = yield* Effect.forEach(
        Record.toEntries(grouped),
        Effect.fnUntraced(function* ([root, group]) {
            const held = new Set(depended.filter((at) => (findProjectForPath(at, roots) ?? root) === root));
            const { packages } = yield* required([['vitest', entry], ...imports.filter(([, from]) => held.has(local(from)))]);
            const setup = Array.dedupe(group.flatMap(Struct.get('setup')));
            const homes = group.map(Struct.get('home')).filter((home) => home !== root && within(home));
            const written = Array.dedupe([...Array.fromNullishOr(outputPath), ...[...group.flatMap(Struct.get('written')), ...shared].map(local)]).filter(inside('.'));
            return {
                root,
                projects: Array.dedupe(group.map(Struct.get('project'))),
                providers: Array.dedupe(group.flatMap(Struct.get('providers'))),
                folders: [root, ...setup.map(posix.dirname)],
                loaded: Array.dedupe([...held, ...setup]),
                globs: Array.dedupe([...homes.map((home) => posix.join(home, '**/*')), ...triggers]).map((at) => posix.join('{workspaceRoot}', at)),
                outputs: written.filter((at) => Array.isReadonlyArrayEmpty(Array.intersection(written, ancestorDirectories(at)))).map((at) => posix.join('{workspaceRoot}', at)),
                packages,
            };
        }),
    );
    const workspaces = suite.listed ? buildPackageJsonPatterns(workspaceRoot, (at) => readJsonFile<PackageJson>(join(workspaceRoot, at))).positive : [];
    const manifests = ['.', dirname(file), ...projects.flatMap(Struct.get('folders'))].flatMap((at) => [posix.join(at, 'package.json'), posix.join(at, 'project.json')]);
    return {
        suites,
        installed,
        sources: Array.dedupe([...depended, 'pnpm-workspace.yaml', 'lerna.json', ...workspaces, ...manifests]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
