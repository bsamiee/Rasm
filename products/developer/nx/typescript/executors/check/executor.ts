import { availableParallelism } from 'node:os';
import { join, resolve } from 'node:path';
import { evaluate } from '@rasm/nx/evaluate';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Clock, Effect, FileSystem, Option, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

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
        jscpd: Schema.Struct({
            config: Schema.String.annotate({ description: 'Workspace-relative jscpd configuration file' }),
        })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Workspace-wide duplicated code check via jscpd' }),
    }).annotate({
        description: 'Runs Oxlint in one batched process across all tasks, concurrently with TypeScript noEmit checks, publint tarball checks, Stylelint stylesheet checks, knip workspace checks, and jscpd duplicated code checks',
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
        const [checked, batches] = yield* Effect.all(
            [
                Effect.forEach(
                    tasks,
                    Effect.fnUntraced(function* ({ options, project }) {
                        const startTime = yield* Clock.currentTimeMillis;
                        const passthrough = Struct.keys(CheckOptions.fields).filter((tool) => options[tool] !== undefined).length === 1 ? options.__unparsed__ : [];
                        const execute = ({ command, cwd = project.data.root, env }: typeof executor.Command.Type) => {
                            const workingDirectory = resolve(context.root, cwd);
                            return run(Array.appendAll(command, passthrough), { cwd: workingDirectory, env: { ...npmRunPathEnv({ cwd: workingDirectory }), ...env } }).pipe(
                                Effect.catchTag('ExitError', Effect.succeed),
                                Effect.map((exited) => ({ success: !Predicate.isTagged(exited, 'ExitError'), output: [exited.stdout, exited.stderr].filter(String.isNonEmpty).join('\n') })),
                            );
                        };
                        const tarballs = yield* Option.fromUndefinedOr(options.publint).pipe(
                            Option.map(({ tarballs: folder }) => resolve(context.root, folder)),
                            Option.map((folder) => fs.glob('*.tgz', { root: folder }).pipe(Effect.map(Array.map((file) => join(folder, file))))),
                            Effect.transposeOption,
                            Effect.map(Option.getOrElse(Array.empty<string>)),
                        );
                        const parallel = [
                            ...tarballs.map((file) => execute({ command: ['publint', 'run', file, '--strict'] })),
                            ...Array.fromNullishOr(options.knip).map(({ config, workspaces }) => execute({ command: ['knip', ...Array.fromNullishOr(config).flatMap((at) => ['--config', at]), ...workspaces.flatMap((workspace) => ['--workspace', workspace])], cwd: '.' })),
                            ...Array.fromNullishOr(options.stylelint).map((command) => execute({ ...command, cwd: command.cwd ?? '.' })),
                            ...Array.fromNullishOr(options.jscpd).map(({ config }) => execute({ command: ['jscpd', '--config', config, '.'], cwd: '.' })),
                        ];
                        const { commands = [], cwd = project.data.root } = options.tsc ?? {};
                        const [serial, independent] = yield* Effect.all([Effect.forEach(commands, (command) => execute({ command, cwd })), Effect.all(parallel, { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
                        return { outcomes: [...serial, ...independent], startTime, endTime: yield* Clock.currentTimeMillis };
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
            const result = lint.get(id);
            return {
                task: id,
                result: {
                    success: outcomes.every(({ success }) => success) && (result?.success ?? true),
                    terminalOutput: [...outcomes.map(({ output }) => output), result?.terminalOutput ?? ''].filter(String.isNonEmpty).join('\n'),
                    startTime: Math.min(startTime, result?.startTime ?? startTime),
                    endTime: Math.max(endTime, result?.endTime ?? endTime),
                },
            };
        });
    }).pipe(Stream.fromIterableEffect),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { check };
