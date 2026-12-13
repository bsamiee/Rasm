import { availableParallelism } from 'node:os';
import { join, resolve } from 'node:path';
import { evaluate } from '@rasm/nx/evaluate';
import { executor } from '@rasm/nx/executor';
import { Array, Clock, Effect, FileSystem, Option, Predicate, Record, Schema, Stream, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class CheckOptions extends Schema.Opaque<CheckOptions>()(
    Schema.Struct({
        oxlint: Schema.Struct({
            config: Schema.optionalKey(Schema.String),
            denyWarnings: Schema.optionalKey(Schema.Boolean),
            maxWarnings: Schema.optionalKey(Schema.Finite),
            nestedProjectRoots: Schema.Array(Schema.String).pipe(Schema.optionalKey),
            lintFilePatterns: Schema.Array(Schema.String).pipe(Schema.optionalKey),
        })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Oxlint options forwarded to @nx/oxlint in one batched process across all tasks' }),
        tsc: Schema.Struct({
            commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray),
            cwd: Schema.optionalKey(Schema.String),
        })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'TypeScript noEmit type-checking commands run for projects without a build target' }),
        publint: Schema.Struct({
            tarballs: Schema.String.annotate({ description: 'Workspace-relative folder holding the tarballs pack wrote' }),
        })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Lints each packed tarball against its package.json with publint --strict' }),
        knip: Schema.Struct({
            config: Schema.optionalKey(Schema.String),
            workspaces: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Workspace-wide unused files, exports, and dependencies check via knip' }),
        stylelint: executor.Command.pipe(Schema.optionalKey).annotate({ description: 'Stylelint command checking the project stylesheets, its cwd relative to the workspace root' }),
    }).annotate({
        description: 'Runs Oxlint in one batched process across all tasks, concurrently with TypeScript noEmit checks, publint tarball checks, Stylelint stylesheet checks, and knip workspace checks',
    }),
) {}

const BatchResults = Schema.Struct({
    results: Schema.Array(
        Schema.Struct({
            task: Schema.String,
            result: Schema.Struct({
                success: Schema.Boolean,
                terminalOutput: Schema.String,
                startTime: Schema.Finite,
                endTime: Schema.Finite,
            }),
        }),
    ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const check = executor.batch(CheckOptions, (tasks, context) =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const linted = tasks.filter(({ options }) => options.oxlint !== undefined);
        const needsSpawn = tasks.some(({ options }) => options.tsc !== undefined || options.publint !== undefined || options.knip !== undefined || options.stylelint !== undefined);
        const spawnDeps = needsSpawn ? yield* Effect.all([Effect.promise(() => import('@rasm/process/child/run')), Effect.promise(() => import('npm-run-path'))], { concurrency: 'unbounded' }) : undefined;
        const envs = new Map<string, Record.ReadonlyRecord<string, string | undefined>>();
        const [checked, batches] = yield* Effect.all(
            [
                spawnDeps === undefined
                    ? Clock.currentTimeMillis.pipe(Effect.map((now) => tasks.map(() => ({ outcomes: Array.empty<{ readonly success: boolean; readonly output: string }>(), startTime: now, endTime: now }))))
                    : Effect.forEach(
                          tasks,
                          Effect.fnUntraced(function* ({ options, project }) {
                              const [{ run }, { npmRunPathEnv }] = spawnDeps;
                              const startTime = yield* Clock.currentTimeMillis;
                              const passthrough = [options.oxlint, options.tsc, options.publint, options.knip, options.stylelint].filter(Predicate.isNotUndefined).length === 1 ? options.__unparsed__ : [];
                              const runCaptured = (argv: Array.NonEmptyReadonlyArray<string>, cwd: string, env: Record.ReadonlyRecord<string, string> = {}) =>
                                  run(argv, { cwd, env: { ...envs.getOrInsertComputed(cwd, (at) => npmRunPathEnv({ cwd: at })), ...env } }).pipe(
                                      Effect.catchTag('ExitError', Effect.succeed),
                                      Effect.map((exited) => ({ success: !Predicate.isTagged(exited, 'ExitError'), output: [exited.stdout, exited.stderr].filter(String.isNonEmpty).join('\n') })),
                                  );
                              const [tsc, publint, knip, stylelint] = yield* Effect.all(
                                  [
                                      Effect.forEach(options.tsc?.commands ?? [], (command) => runCaptured(Array.appendAll(command, passthrough), resolve(context.root, options.tsc?.cwd ?? project.data.root))),
                                      Option.fromUndefinedOr(options.publint).pipe(
                                          Option.map(({ tarballs }) => resolve(context.root, tarballs)),
                                          Option.map((folder) => fs.glob('*.tgz', { root: folder }).pipe(Effect.flatMap(Effect.forEach((file) => runCaptured(['publint', 'run', join(folder, file), '--strict', ...passthrough], resolve(context.root, project.data.root)), { concurrency: 'unbounded' })))),
                                          Effect.transposeOption,
                                      ),
                                      options.knip === undefined ? Effect.succeedNone : Effect.asSome(runCaptured(['knip', ...Array.fromNullishOr(options.knip.config).flatMap((at) => ['--config', at]), ...options.knip.workspaces.flatMap((workspace) => ['--workspace', workspace]), ...passthrough], context.root)),
                                      options.stylelint === undefined ? Effect.succeedNone : Effect.asSome(runCaptured(Array.appendAll(options.stylelint.command, passthrough), resolve(context.root, options.stylelint.cwd ?? '.'), options.stylelint.env)),
                                  ],
                                  { concurrency: 'unbounded' },
                              );
                              return { outcomes: [...tsc, ...Option.getOrElse(publint, Array.empty), ...Option.toArray(knip), ...Option.toArray(stylelint)], startTime, endTime: yield* Clock.currentTimeMillis };
                          }),
                          { concurrency: availableParallelism() },
                      ),
                Array.isReadonlyArrayNonEmpty(linted)
                    ? Effect.asSome(
                          evaluate({
                              worker: import.meta.resolve('#/executors/check/worker'),
                              reply: BatchResults,
                              task: {
                                  taskGraph: {
                                      roots: linted.map(Struct.get('id')),
                                      tasks: Record.fromIterableWith(linted, ({ id, target, project }) => [id, { id, target: { project: project.name, target }, projectRoot: project.data.root, overrides: {}, outputs: [], parallelism: true, cache: true }]),
                                      dependencies: Record.fromIterableWith(linted, ({ id }) => [id, []]),
                                      continuousDependencies: Record.fromIterableWith(linted, ({ id }) => [id, []]),
                                  },
                                  inputs: Record.fromIterableWith(linted, ({ id, options }) => [id, { ...options.oxlint, ...(options.__unparsed__.length > 0 && { __unparsed__: [...options.__unparsed__] }) }]),
                                  context: {
                                      root: context.root,
                                      cwd: context.cwd,
                                      isVerbose: context.isVerbose,
                                      projectGraph: { nodes: {}, dependencies: {} },
                                      projectsConfigurations: {
                                          version: context.projectsConfigurations.version,
                                          projects: Record.fromIterableWith(linted, ({ project }) => [project.name, { root: project.data.root }]),
                                      },
                                      nxJsonConfiguration: {},
                                  },
                              },
                          }),
                      )
                    : Effect.succeedNone,
            ],
            { concurrency: 'unbounded' },
        );
        const lint = new Map(Option.match(batches, { onNone: Array.empty, onSome: Struct.get('results') }).map(({ task, result }) => [task, result]));
        return Array.zipWith(tasks, checked, ({ id }, { outcomes, startTime, endTime }) => {
            const result = Array.fromNullishOr(lint.get(id));
            return {
                task: id,
                result: {
                    success: outcomes.every(({ success }) => success) && result.every(({ success }) => success),
                    terminalOutput: [...outcomes.map(({ output }) => output), ...result.map(({ terminalOutput }) => terminalOutput)].filter(String.isNonEmpty).join('\n'),
                    startTime: Math.min(startTime, ...result.map((entry) => entry.startTime)),
                    endTime: Math.max(endTime, ...result.map((entry) => entry.endTime)),
                },
            };
        });
    }).pipe(Stream.fromIterableEffect),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { check };
