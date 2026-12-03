import { posix } from 'node:path';
import { isWorkspacePath } from '@rasm/nx/files';
import type { Workspace } from '@rasm/nx/inference';
import { Array, Effect, Result, Schema, Struct } from 'effect';
import plugin from '#/package.json' with { type: 'json' };
import type { evaluate } from '#/worker';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX_RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/u;
const NX_COMMAND = /(?:^|\s)nx(?:@\S+)?\s/u;

// --- [MODELS] --------------------------------------------------------------------------

const Target = Schema.Struct({ project: Schema.String, target: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ options: { outputPath }, load, relativize, findPackages }: Workspace, file: string) {
    const { environment, scripts, routes, reported, commands, suites, loaded } = yield* load<typeof evaluate>(file, { outputPath });
    const { packages, installed } = findPackages(file, ['@playwright/test'], loaded);
    const [tasks, unparsed] = Array.partition(commands, (command) => Result.mapError(Schema.decodeUnknownResult(Target)(NX_RUN.exec(command)?.groups), () => command));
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
        warnings: unparsed.filter((command) => NX_COMMAND.test(command)).map((command) => `${plugin.name} reads no Nx task from webServer command "${command}" in ${file}, so test--playwright waits on no server task`),
        sources: loaded,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
