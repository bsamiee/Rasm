import { createRequire } from 'node:module';
import { posix } from 'node:path';
import { emitPluginWorkerLog } from '@nx/devkit/internal';
import { isWorkspacePath } from '@rasm/nx/files';
import type { Workspace } from '@rasm/nx/inference';
import { Array, Effect, Result, Schema, Struct } from 'effect';
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX_RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/u;
const NX_COMMAND = /(?:^|\s)nx(?:@\S+)?\s/u;

// --- [MODELS] --------------------------------------------------------------------------

const Config = Schema.Struct({
    loaded: Schema.Array(Schema.String),
    environment: Schema.Array(Schema.String),
    scripts: Schema.Array(Schema.String),
    routes: Schema.Array(Schema.String),
    reported: Schema.Array(Schema.String),
    commands: Schema.Array(Schema.String),
    suites: Schema.Array(Schema.Struct({ name: Schema.String, outputDir: Schema.String, testDir: Schema.String, default: Schema.Boolean, closure: Schema.Array(Schema.String), found: Schema.Boolean })),
});
const Target = Schema.Struct({ project: Schema.String, target: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const require = createRequire(import.meta.url);

const read = Effect.fnUntraced(function* ({ load, relativize, findPackages }: Workspace, file: string, outputPath: string | undefined) {
    const { environment, scripts, routes, reported, commands, suites, loaded } = yield* load(require.resolve('#/worker'), file, Config, { outputPath });
    const { packages, installed } = findPackages(file, ['@playwright/test'], loaded);
    const [tasks, unparsed] = Array.partition(commands, (command) => Result.mapError(Schema.decodeUnknownResult(Target)(NX_RUN.exec(command)?.groups), () => command));
    const unread = unparsed.filter((command) => NX_COMMAND.test(command));
    yield* Effect.forEach(unread, (command) => Effect.sync(() => emitPluginWorkerLog('warn', `${plugin.name} reads no Nx task from webServer command "${command}" in ${file}, so test--playwright waits on no server task`)), { discard: true });
    return {
        packages,
        installed,
        environment,
        loaded: [...loaded, ...scripts.map(relativize).filter(isWorkspacePath)],
        scanned: Array.dedupe(suites.map(({ testDir }) => posix.join(relativize(testDir), '**/*'))).filter(isWorkspacePath),
        servers: Array.dedupe(tasks),
        reported: Array.dedupe(reported.map(relativize)),
        suites: suites.map((suite) => ({ ...Struct.omit(suite, ['testDir']), outputDir: relativize(suite.outputDir) })),
        routes,
        sources: loaded,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
