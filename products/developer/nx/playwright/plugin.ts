import { posix } from 'node:path';
import { env } from 'node:process';
import { hashObject } from '@nx/devkit/internal';
import { globbed } from '@rasm/nx/files';
import { caching, infer } from '@rasm/nx/inference';
import { line } from '@rasm/nx/runtime';
import { Array, Effect, Order, Record, Schema, Struct } from 'effect';
import { matchOutputPaths } from 'nx/src/native';
import { read } from '#/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/playwright.config.{js,mjs,ts,cjs,mts,cts}', Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }), function* (files, { outputPath }, workspace) {
    const pass = yield* caching<Effect.Success<ReturnType<typeof read>>>({
        modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')],
        extra: ({ environment, scanned }, root) => globbed(root, scanned).pipe(Effect.map(Array.prepend(hashObject(Record.fromIterableWith(environment, (name) => [name, env[name] ?? null]))))),
    });
    const configs = files.filter((file) => workspace.holds(posix.dirname(file)));
    return yield* workspace.forEach(
        configs,
        Effect.fnUntraced(function* (file) {
            const home = posix.dirname(file);
            const { loaded, scanned, packages, environment, servers, reported, routes, suites } = yield* pass.recall(file, read(workspace.workspaceRoot, file, outputPath !== undefined));
            const to = posix.relative(home, outputPath ?? home);
            const routed = outputPath === undefined ? [] : ['test-results', ...routes].map((leaf) => posix.join(outputPath, leaf));
            const unrouted = (entry: string, folders: readonly string[]) =>
                matchOutputPaths(
                    [entry, ...routed.map((at) => `!${at}`)].map((at) => at.replaceAll('{projectName}', '{*,*/*}')),
                    [...folders],
                );
            const apart =
                outputPath === undefined
                    ? []
                    : unrouted(
                          outputPath,
                          suites.map(({ outputDir }) => outputDir),
                      );
            const packed = suites.filter(({ found }, index) => found && apart[index] === true);
            const reached = new Set(packed.flatMap(Struct.get('closure')));
            const tested = packed.length > 0 ? suites.filter(({ name, default: selectable, found }) => selectable && found && !reached.has(name)) : suites;
            const test = (chosen: typeof suites, ...flags: readonly string[]) => `playwright test --forbid-only {args} ${line([...(packed.length > 0 ? chosen.map(({ name }) => `--project=${name}`) : []), ...flags])}`.trimEnd();
            const needs = {
                dependsOn: ['codegen--*', '^codegen--*', '^build--vite', ...Record.collect(Array.groupBy(servers, Struct.get('target')), (target, rows) => ({ projects: rows.map(Struct.get('project')), target, waitFor: 'ready' as const }))],
                cache: true,
                inputs: [
                    'default',
                    ...(workspace.input(home) === 'production' ? ['^production', '^{projectRoot}/tsconfig*.json'] : ['^default']),
                    ...(yield* workspace.compilerOptions(home)),
                    ...Array.dedupe([...loaded, ...scanned])
                        .filter((at) => posix.dirname(at) !== home)
                        .map((at) => posix.join('{workspaceRoot}', at)),
                    ...environment.filter((name) => name !== 'CI').map((name) => ({ env: name })),
                    { dependentTasksOutputFiles: '**/*', transitive: true },
                    { externalDependencies: packages },
                ],
            };
            const help = { command: `${workspace.exec} playwright test --help`, example: { args: ['--project', '<name>'] } };
            const targets = {
                ...(tested.length > 0 && {
                    'test--playwright': {
                        command: test(tested, ...(outputPath === undefined ? [] : [`--output=${posix.join(to, 'test-results')}`])),
                        options: { cwd: home, ...(routed.length > 0 && routes.length > 0 && { env: Record.fromIterableWith(routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(to, name)]) }) },
                        ...needs,
                        outputs: Array.dedupe([
                            ...routed,
                            ...(outputPath === undefined ? tested.map(({ outputDir }) => outputDir) : []),
                            ...Array.zip(reported, unrouted('**', reported))
                                .filter(([, kept]) => kept)
                                .map(([at]) => at),
                        ]).map((at) => posix.join('{workspaceRoot}', at)),
                        metadata: {
                            description:
                                'Runs with playwright test every Playwright project of the config that a run without --project selects and pack--playwright does not run, with the projects each depends on and its teardown, after the Vite build of each project the suite depends on and once the Nx task each reused webServer row runs is ready',
                            help,
                        },
                    },
                }),
                ...(packed.length > 0 && {
                    'pack--playwright': {
                        command: test(packed, '--reporter=list'),
                        options: { cwd: home },
                        ...needs,
                        inputs: [...needs.inputs, workspace.platform],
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
