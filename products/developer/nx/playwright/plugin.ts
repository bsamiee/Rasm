import { posix } from 'node:path';
import { env } from 'node:process';
import type { CreateNodes, CreateNodesContext } from '@nx/devkit';
import { getDaemonClientEnvGeneration, globWithWorkspaceContext, hashObject, quoteShellArg } from '@nx/devkit/internal';
import { type Anchor, contains, extended, inferringFiles, manifested, namedInput, child, type Pass, PLATFORM, projected, templated } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, Function, Option, Order, Record, Schema, Struct } from 'effect';
import { read } from '#/config';

// --- [TYPES] ---------------------------------------------------------------------------

type Resolved = Effect.Success<ReturnType<typeof read>>;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({
    description:
        'outputPath: workspace folder a suite writes test-results and the files of the html, blob, and perfetto reporters to, {projectName} naming the project, each config project with its own outputDir under it and test files its testMatch finds running as pack--playwright into that outputDir, absent leaves Playwright its own folders and infers no pack--playwright',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const invocation = (flags: readonly string[]) => ['playwright test --forbid-only', ...Array.match(flags, { onEmpty: () => [], onNonEmpty: (given) => ['{args}', ...given.map(quoteShellArg)] })].join(' ');

const inferred = Effect.fnUntraced(function* (file: string, pass: Pass<Resolved>, { outputPath }: typeof Options.Type, context: CreateNodesContext, anchor: Anchor, configs: readonly string[]) {
    const home = posix.dirname(file);
    const { loaded, scanned, packages, environment, servers, reported, routes, suites } = yield* pass.recall(file, read(context.workspaceRoot, file, outputPath !== undefined));
    const routed = Option.fromUndefinedOr(outputPath).pipe(
        Option.map((at) => posix.relative(home, at)),
        Option.match({
            onNone: () => ({ flags: [], env: {}, held: [] }),
            onSome: (to) => ({ flags: [`--output=${posix.join(to, 'test-results')}`], env: Record.fromIterableWith(routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(to, name)]), held: ['test-results', ...routes].map((leaf) => posix.join(home, to, leaf)) }),
        }),
    );
    const under = Option.map(Option.fromUndefinedOr(outputPath), contains);
    const holding = routed.held.map(contains);
    const unheld = (at: string) => !holding.some(Function.apply(at));
    const packed = suites.filter(({ outputDir, found }) => found && unheld(outputDir) && Option.exists(under, Function.apply(outputDir)));
    const reached = new Set(packed.flatMap(Struct.get('closure')));
    const tested = Array.isReadonlyArrayNonEmpty(packed) ? suites.filter(({ name, default: selectable, found }) => selectable && found && !reached.has(name)) : suites;
    const selected = (chosen: typeof suites) => chosen.map(({ name }) => `--project=${name}`);
    const outside = Record.filter(
        { ...Record.fromIterableWith(yield* extended(anchor, home), (at) => [at, { json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions', 'extends'] }]), ...Record.fromIterableWith([...loaded, ...scanned], (at) => [at, posix.join('{workspaceRoot}', at)]) },
        (_input, at) => !child(home)(at),
    );
    const needs = {
        dependsOn: ['codegen--*', '^codegen--*', '^build--vite', ...Record.collect(Array.groupBy(servers, Struct.get('target')), (target, rows) => ({ projects: rows.map(({ project }) => project), target, waitFor: 'ready' as const }))],
        cache: true,
        inputs: [
            'default',
            ...(namedInput(home, context) === 'production' ? ['^production', '^{projectRoot}/tsconfig*.json'] : ['^default']),
            ...Object.values(outside),
            ...environment.filter((name) => name !== 'CI').map((name) => ({ env: name })),
            { dependentTasksOutputFiles: '**/*', transitive: true },
            { externalDependencies: Array.dedupe(['@playwright/test', ...packages]) },
        ],
    };
    const help = { command: `${anchor.exec} playwright test --help`, example: { args: ['--project', '<name>'] } };
    const test = Array.isReadonlyArrayNonEmpty(tested)
        ? {
              playwright: {
                  command: invocation([...(Array.isReadonlyArrayNonEmpty(packed) ? selected(tested) : []), ...routed.flags]),
                  options: { cwd: home, ...(Record.isEmptyRecord(routed.env) ? {} : { env: routed.env }) },
                  ...needs,
                  outputs: Array.dedupe([...routed.held, ...(outputPath === undefined ? tested.map(({ outputDir }) => outputDir) : []), ...reported.filter(unheld)]).map(templated(home)),
                  metadata: {
                      description:
                          'Runs with playwright test every Playwright project of the config that a run without --project selects and pack--playwright does not run, with the projects each depends on and its teardown, after the Vite build of each project the suite depends on and once the Nx task each reused webServer row runs is ready',
                      help,
                  },
              },
          }
        : {};
    const pack = Array.isReadonlyArrayNonEmpty(packed)
        ? {
              playwright: {
                  command: invocation([...selected(packed), '--reporter=list']),
                  options: { cwd: home },
                  ...needs,
                  inputs: [...needs.inputs, PLATFORM],
                  dependsOn: Array.isReadonlyArrayNonEmpty(tested) ? [...needs.dependsOn, 'test--playwright'] : needs.dependsOn,
                  outputs: Array.dedupe(suites.filter(({ name }) => reached.has(name)).map(({ outputDir }) => templated(home)(outputDir))),
                  metadata: {
                      description: `Writes the files of the Playwright projects ${packed.map(({ name }) => name).join(', ')} into each one's own outputDir under outputPath, which playwright test empties first, running the projects each depends on and its teardown into their own outputDir, once test--playwright passes where the config holds other projects`,
                      help,
                  },
              },
          }
        : {};
    const clean =
        Array.isReadonlyArrayNonEmpty(configs) && Array.min(configs, Order.String) === file
            ? {
                  playwright: {
                      configurations: { cache: { commands: [['playwright', 'clear-cache']], cwd: home } },
                      metadata: {
                          description: 'Under configuration cache, empties the Playwright transform cache every config of the workspace shares with playwright clear-cache, on the project of its first config alone',
                          help: { command: `${anchor.exec} playwright clear-cache --help`, example: { args: ['--config', '<file>'] } },
                      },
                  },
              }
            : {};
    const stated = yield* manifested(context.workspaceRoot, home);
    return { projects: { [home]: projected(home, 'playwright', { test, pack, clean }, stated, anchor, { tags: ['host:browser'] }) } };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    '**/playwright.config.{js,mjs,ts,cjs,mts,cts}',
    inferringFiles(
        Options,
        run,
        {
            name: 'playwright.hash',
            modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')],
            extra: ({ environment, scanned }: Resolved, root) => Effect.promise(() => globWithWorkspaceContext(root, [...scanned])).pipe(Effect.map(Array.prepend(hashObject(Record.fromIterableWith(environment, (name) => [name, env[name] ?? null]))))),
            steady: getDaemonClientEnvGeneration,
        },
        (files, { holds }) => Effect.succeed(files.filter((file) => holds(posix.dirname(file)))),
        inferred,
    ),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
