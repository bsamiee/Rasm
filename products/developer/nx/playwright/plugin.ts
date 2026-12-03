import { posix } from 'node:path';
import { env } from 'node:process';
import { hashObject } from '@nx/devkit/internal';
import { infer, type Workspace } from '@rasm/nx/inference';
import { Array, Effect, Order, Record, Result, Schema, String, Struct } from 'effect';
import { matchOutputPaths } from 'nx/src/native';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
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
        loaded: [...loaded, ...scripts.map(relativize)],
        scanned: Array.dedupe(suites.map(({ testDir }) => posix.join(relativize(testDir), '**/*'))).filter(isContainedRelativePath),
        servers: Array.dedupe(tasks),
        reported: Array.dedupe(reported.map(relativize)),
        suites: suites.map((suite) => ({ ...Struct.omit(suite, ['testDir']), outputDir: relativize(suite.outputDir) })),
        routes,
        warnings: unparsed.filter((command) => NX_COMMAND.test(command)).map((command) => `${plugin.name} reads no Nx task from webServer command "${command}" in ${file}, so test--playwright waits on no server task`),
        sources: loaded,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/playwright.config.{js,mjs,ts,cjs,mts,cts}', function* (files, workspace) {
    const { outputPath } = workspace.options;
    const configs = files.filter((file) => workspace.isProject(posix.dirname(file)));
    const readScanned = ({ environment, scanned }: Effect.Success<ReturnType<typeof read>>) =>
        Effect.map(
            Effect.promise(() => multiGlobWithWorkspaceContext(workspace.workspaceRoot, [...scanned])),
            (found) => [...found.flat(), hashObject(Record.fromIterableWith(environment, (name) => [name, env[name] ?? null]))],
        );
    return yield* workspace.forEach(
        configs,
        Effect.fnUntraced(function* (file) {
            const home = posix.dirname(file);
            const { loaded, scanned, packages, environment, servers, reported, routes, suites } = yield* workspace.memoize(file, read(workspace, file), readScanned);
            const to = posix.relative(home, outputPath ?? home);
            const folders = outputPath === undefined ? [] : ['test-results', ...routes].map((leaf) => posix.join(outputPath, leaf));
            const apart = (under: string) => (at: string) => matchOutputPaths(Array.map([under, ...folders.map((folder) => `!${folder}`)], String.replaceAll('{projectName}', '{*,*/*}')), [at]).includes(true);
            const packed = suites.filter(({ found, outputDir }) => found && outputPath !== undefined && apart(outputPath)(outputDir));
            const reached = new Set(packed.flatMap(Struct.get('closure')));
            const tested = packed.length > 0 ? suites.filter(({ name, default: selectable, found }) => selectable && found && !reached.has(name)) : suites;
            const test = (chosen: typeof suites, ...flags: readonly string[]) => ['playwright', 'test', '--forbid-only', ...(packed.length > 0 ? chosen.map(({ name }) => `--project=${name}`) : []), ...flags];
            const needs = {
                executor: 'nx:run-commands',
                dependsOn: ['codegen--*', '^codegen--*', '^build--vite', ...Record.collect(Array.groupBy(servers, Struct.get('target')), (target, rows) => ({ projects: rows.map(Struct.get('project')), target, waitFor: 'ready' as const }))],
                cache: true,
                inputs: ['default', '^{projectRoot}/tsconfig*.json', ...(yield* workspace.configInputs(home, { packages, loaded: Array.dedupe([...loaded, ...scanned]) })), ...environment.filter((name) => name !== 'CI').map((name) => ({ env: name }))],
            };
            const help = { command: `${workspace.exec} playwright test --help`, example: { args: ['--project', '<name>'] } };
            const targets = {
                ...(tested.length > 0 && {
                    'test--playwright': {
                        options: { command: test(tested, ...(outputPath === undefined ? [] : [`--output=${posix.join(to, 'test-results')}`])), cwd: home, ...(routes.length > 0 && { env: Record.fromIterableWith(routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(to, name)]) }) },
                        ...needs,
                        outputs: Array.dedupe([...folders, ...(outputPath === undefined ? tested.map(({ outputDir }) => outputDir) : []), ...reported.filter(apart('**'))]).map((at) => posix.join('{workspaceRoot}', at)),
                        metadata: {
                            description:
                                'Runs with playwright test every Playwright project of the config that a run without --project selects and pack--playwright does not run, with the projects each depends on and its teardown, after the Vite build of each project the suite depends on and once the Nx task each reused webServer row runs is ready',
                            help,
                        },
                    },
                }),
                ...(packed.length > 0 && {
                    'pack--playwright': {
                        options: { command: test(packed, '--reporter=list'), cwd: home },
                        ...needs,
                        inputs: [...needs.inputs, 'platform'],
                        dependsOn: [...needs.dependsOn, ...(tested.length > 0 ? ['test--playwright'] : [])],
                        outputs: Array.dedupe(suites.filter(({ name }) => reached.has(name)).map(({ outputDir }) => posix.join('{workspaceRoot}', outputDir))),
                        metadata: {
                            description: `Writes the files of the Playwright projects ${packed.map(({ name }) => name).join(', ')} into each one's own outputDir under outputPath, which playwright test empties first, running the projects each depends on and its teardown into their own outputDir, once test--playwright passes where the config holds other projects`,
                            help,
                        },
                    },
                }),
                ...(configs.every(Order.isGreaterThanOrEqualTo(Order.String)(file)) && {
                    'clean--playwright': {
                        configurations: { cache: { commands: [['playwright', 'clear-cache']], cwd: home } },
                        metadata: {
                            description: 'Under configuration cache, empties the Playwright transform cache every config of the workspace shares with playwright clear-cache, on the project of its first config alone',
                            help: { command: `${workspace.exec} playwright clear-cache --help`, example: { args: ['--config', '<file>'] } },
                        },
                    },
                }),
            };
            return { projects: { [home]: { tags: ['host:browser'], metadata: { technologies: ['playwright'] }, targets } } };
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
