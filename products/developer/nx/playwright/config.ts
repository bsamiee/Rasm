import { join, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { normalizePath } from '@nx/devkit';
import { emitPluginWorkerLog } from '@nx/devkit/internal';
import { within } from '@rasm/nx/files';
import { required } from '@rasm/nx/inference';
import { NxError, request } from '@rasm/nx/runtime';
import { Array, Effect, Filter, flow, Option, Result, Schema, Struct } from 'effect';
import plugin from '#/package.json' with { type: 'json' };
import type { Task } from '#/worker';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKER = fileURLToPath(import.meta.resolve('#/worker'));
const RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/u;
const NX = /(?:^|\s)nx(?:@\S+)?\s/u;

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.Struct({
    edges: Schema.Array(Schema.Tuple([Schema.String, Schema.String, Schema.String])),
    environment: Schema.Array(Schema.String),
    scripts: Schema.Array(Schema.String),
    routes: Schema.Array(Schema.String),
    reported: Schema.Array(Schema.String),
    commands: Schema.Array(Schema.String),
    suites: Schema.Array(Schema.Struct({ name: Schema.String, outputDir: Schema.String, testDir: Schema.String, default: Schema.Boolean, closure: Schema.Array(Schema.String), found: Schema.Boolean })),
});
type Loaded = typeof Loaded.Encoded;
const Target = Schema.Struct({ project: Schema.String, target: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (workspaceRoot: string, file: string, routed: boolean) {
    const local = (at: string) => normalizePath(relative(workspaceRoot, at));
    const { edges, environment, scripts, routes, reported, commands, suites } = yield* request(
        Effect.sync(() => new Worker(WORKER, { workerData: [join(workspaceRoot, file), routed] satisfies Task })),
        Loaded,
        NxError.of({ _tag: 'Failed', step: 'playwright load' }, file),
    );
    const workspaced = flow(Option.liftThrowable(fileURLToPath), Option.map(local), Option.filter(within));
    const loaded = Array.dedupe([
        file,
        ...Array.filterMap(
            edges,
            Filter.fromPredicateOption(([url]) => workspaced(url)),
        ),
    ]);
    const { packages, installed } = yield* required([
        ['@playwright/test', join(workspaceRoot, file)],
        ...Array.filterMap(
            edges,
            Filter.fromPredicateOption(([, specifier, parent]) => Option.as(workspaced(parent), [specifier, parent] as const)),
        ),
    ]);
    const [tasks, unparsed] = Array.partition(commands, (command) => Result.mapError(Schema.decodeUnknownResult(Target)(RUN.exec(command)?.groups), () => command));
    const unread = unparsed.filter((command) => NX.test(command));
    yield* Effect.forEach(unread, (command) => Effect.sync(() => emitPluginWorkerLog('warn', `${plugin.name} reads no Nx task from webServer command "${command}" in ${file}, so test--playwright waits on no server task`)), { discard: true });
    return {
        packages,
        installed,
        environment,
        loaded: [...loaded, ...scripts.map(local).filter(within)],
        scanned: Array.dedupe(suites.map(({ testDir }) => posix.join(local(testDir), '**/*'))).filter(within),
        servers: Array.dedupe(tasks),
        reported: Array.dedupe(reported.map(local)),
        suites: suites.map((suite) => ({ ...Struct.omit(suite, ['testDir']), outputDir: local(suite.outputDir) })),
        routes,
        sources: loaded,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Loaded, read };
