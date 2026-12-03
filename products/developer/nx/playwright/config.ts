import { join, posix, relative } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { emitPluginWorkerLog } from '@nx/devkit/internal';
import { within } from '@rasm/nx/files';
import { required, type Workspace } from '@rasm/nx/inference';
import { Array, Effect, Result, Schema, Struct } from 'effect';
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/u;
const NX = /(?:^|\s)nx(?:@\S+)?\s/u;

// --- [MODELS] --------------------------------------------------------------------------

const Config = Schema.Struct({
    environment: Schema.Array(Schema.String),
    scripts: Schema.Array(Schema.String),
    routes: Schema.Array(Schema.String),
    reported: Schema.Array(Schema.String),
    commands: Schema.Array(Schema.String),
    suites: Schema.Array(Schema.Struct({ name: Schema.String, outputDir: Schema.String, testDir: Schema.String, default: Schema.Boolean, closure: Schema.Array(Schema.String), found: Schema.Boolean })),
});
const Target = Schema.Struct({ project: Schema.String, target: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ workspaceRoot, load }: Workspace, file: string, outputPath: string | undefined) {
    const entry = join(workspaceRoot, file);
    const local = (at: string) => normalizePath(relative(workspaceRoot, at));
    const {
        reply: { environment, scripts, routes, reported, commands, suites },
        loaded,
        imports,
    } = yield* load(file, { entry, outputPath }, Config);
    const { packages, installed } = yield* required([['@playwright/test', entry], ...imports]);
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

export { read };
