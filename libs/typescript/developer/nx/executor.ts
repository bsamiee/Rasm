import { relative, resolve } from 'node:path';
import type { ExecutorContext, ProjectGraphProjectNode, TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createTaskId } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, ConfigProvider, Console, Effect, Function, type Layer, Option, Predicate, Pull, Record, Schema, SchemaTransformation, Stream, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { Runtime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type ExecutorOptions = Schema.Decoder<object> & { readonly fields: object };

// --- [MODELS] --------------------------------------------------------------------------

class Run extends Schema.Opaque<Run>()(
    Schema.Struct({
        dryRun: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie))),
        __unparsed__: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
) {}

class Command extends Schema.Opaque<Command>()(
    Schema.Struct({
        command: Schema.NonEmptyArray(Schema.String),
        cwd: Schema.optionalKey(Schema.String),
        env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        forwardAllArgs: Schema.optionalKey(Schema.Boolean),
        when: Schema.optionalKey(Schema.NonEmptyArray(Schema.String)),
    }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), Command]).pipe(Schema.decodeTo(Command, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly run = (stated: Command, options: { readonly root: string; readonly cwd: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly dryRun: boolean; readonly __unparsed__: readonly string[] }) => {
        const argv = (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command;
        const spawned = { cwd: resolve(options.root, stated.cwd ?? options.cwd), env: { ...options.env, ...stated.env } };
        const when = Option.fromUndefinedOr(stated.when);
        const gate = Option.match(when, {
            onNone: () => Effect.succeed(true),
            onSome: (probe) =>
                run(probe, spawned).pipe(
                    Effect.as(true),
                    Effect.catchTag('ExitError', ({ message }) => Effect.as(Console.log(`skipped: ${CommandLine.display(argv)}, ${message}`), false)),
                ),
        });
        return options.dryRun ? Console.log(`would run: ${CommandLine.display(argv)}${Option.match(when, { onNone: () => '', onSome: (probe) => ` when ${CommandLine.display(probe)} succeeds` })}`) : Effect.when(run(argv, { ...spawned, stdout: 'inherit', stderr: 'inherit' }), gate);
    };
}

class Step extends Schema.Opaque<Step>()(
    Schema.Struct({
        executor: Schema.NonEmptyString,
        options: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        forwardAllArgs: Schema.optionalKey(Schema.Boolean),
    }),
) {
    static readonly run = (stated: Step, options: { readonly context: ExecutorContext; readonly dryRun: boolean; readonly __unparsed__: readonly string[] }) =>
        Effect.gen(function* () {
            const { context } = options;
            const [{ parseExecutor }, { getExecutorInformation }, { combineOptionsForExecutor }] = yield* Effect.promise(() => Promise.all([import('@nx/devkit/internal'), import('nx/src/command-line/run/executor-utils'), import('nx/src/utils/params')]));
            const [provider, name] = parseExecutor(stated.executor);
            const { implementationFactory, schema } = getExecutorInformation(provider, name, context.root, context.projectsConfigurations.projects);
            const combined = combineOptionsForExecutor(options.dryRun ? { dryRun: true } : {}, undefined, { options: stated.options }, schema, context.projectName ?? null, relative(context.root, context.cwd), context.isVerbose);
            const forwarded = (stated.forwardAllArgs ?? true) && Array.isReadonlyArrayNonEmpty(options.__unparsed__) ? { ...combined, __unparsed__: [...options.__unparsed__] } : combined;
            const produced = yield* Effect.sync(() => implementationFactory()(forwarded, { ...context, target: { ...context.target, executor: stated.executor, options: forwarded } }));
            const outcomes = Symbol.asyncIterator in produced ? yield* Stream.runCollect(Stream.fromAsyncIterable(produced, (cause) => new Cause.UnknownError(cause))) : [yield* Effect.promise(() => produced)];
            return outcomes.every(({ success }) => success) ? undefined : yield* new Cause.UnknownError(undefined, `${stated.executor} failed for ${context.projectName ?? context.root}`);
        });
    static readonly Entry = Schema.Union([Command.Entry, Step]);
    static readonly perform = (entry: Command | Step, options: Parameters<typeof Command.run>[1] & Parameters<typeof Step.run>[1]) =>
        Effect.gen(function* () {
            return isStep(entry) ? yield* Step.run(entry, options) : yield* Effect.asVoid(Command.run(entry, options));
        });
}

const isStep = Schema.is(Step);

// --- [OPERATIONS] ----------------------------------------------------------------------

const defaulted = <S extends Schema.Top>(schema: S, fallback: S['Type'], description?: string) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback))).annotate(description === undefined ? { default: fallback } : { description, default: fallback });

const decodeOptions = <S extends ExecutorOptions>(options: S) =>
    Effect.fnUntraced(function* (raw: unknown) {
        const [stated, base] = yield* Effect.all([Schema.decodeUnknownEffect(options)(raw), Schema.decodeUnknownEffect(Run)(raw)]);
        return { ...stated, dryRun: base.dryRun, __unparsed__: base.__unparsed__.filter((word) => !('dryRun' in options.fields && /^--(?:no-)?dry-?run(?:=|$)/iu.test(word))) };
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const executor = Object.assign(
    <S extends ExecutorOptions>(
        options: S,
        body: (
            stated: S['Type'] & Run,
            context: ExecutorContext & {
                readonly project: ProjectGraphProjectNode;
                readonly files: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly sources: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly outputs: (target: string) => Effect.Effect<readonly string[], Cause.NoSuchElementError>;
            },
        ) => Effect.fn.Return<unknown, Error | readonly Error[] | Cause.Done<string>, Runtime['Services']>,
    ) => {
        const decode = decodeOptions(options);
        const operate = Effect.fnUntraced(body);
        return Object.assign(
            Effect.fnUntraced(
                function* (raw: unknown, context: ExecutorContext) {
                    const { configurationName, projectGraph, root } = context;
                    const [decoded, project, target] = yield* Effect.all([decode(raw), Effect.fromNullishOr(projectGraph.nodes[context.projectName ?? '']), Effect.fromNullishOr(context.targetName)]);
                    const opening = Effect.gen(function* () {
                        const { HashPlanInspector } = yield* Effect.promise(() => import('nx/src/hasher/hash-plan-inspector'));
                        const inspector = new HashPlanInspector(projectGraph, root, context.nxJsonConfiguration);
                        yield* Effect.promise(() => inspector.init());
                        return inspector;
                    });
                    const inspector = yield* Effect.cached(opening);
                    const outputs = Effect.fnUntraced(function* (of: string) {
                        const id = createTaskId(project.name, of, configurationName);
                        const inspected = (yield* inspector).inspectTaskInputs({ project: project.name, target: of, ...(configurationName !== undefined && { configuration: configurationName }) });
                        const written = inspected[id]?.depOutputs ?? [];
                        const dependencies = Array.difference(Record.keys(inspected), [id]);
                        return written.length > 0 || dependencies.length === 0 ? written.toSorted() : yield* new Cause.NoSuchElementError(`dependentTasksOutputFiles of ${id} from ${dependencies.join(' ')}`);
                    });
                    const files = outputs(target);
                    const sources = Effect.filterOrElse(files, Array.isReadonlyArrayNonEmpty, () =>
                        Effect.promise(() => import('@nx/devkit')).pipe(
                            Effect.flatMap(({ createProjectFileMapUsingProjectGraph }) => Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph))),
                            Effect.map((owned) => (owned[project.name] ?? []).map(Struct.get('file'))),
                        ),
                    );
                    yield* Pull.catchDone(operate(decoded, { ...context, project, files, sources, outputs }), Console.log);
                    return { success: true };
                },
                (effect) => Runtime(effect),
            ),
            { options },
        );
    },
    {
        batch: <S extends ExecutorOptions>(
            options: S,
            body: (tasks: readonly { readonly id: string; readonly target: string; readonly options: S['Type'] & Run; readonly project: ProjectGraphProjectNode }[], context: ExecutorContext) => Stream.Stream<BatchExecutorTaskResult, Error | readonly Error[], Layer.Success<typeof Runtime.layer>>,
        ) => {
            const decode = decodeOptions(options);
            return Object.assign(
                (...call: readonly [raw: unknown, context: ExecutorContext] | readonly [graph: TaskGraph, raw: Record.ReadonlyRecord<string, unknown>, overrides: unknown, context: ExecutorContext]) => {
                    const singleTask = call.length === 2;
                    const context = singleTask ? call[1] : call[3];
                    const { projectName = '', targetName = '', configurationName, projectGraph } = context;
                    const stated = singleTask ? [[createTaskId(projectName, targetName, configurationName), projectName, targetName, call[0]] as const] : Record.values(call[0].tasks).map(({ id, target }) => [id, target.project, target.target, call[1][id]] as const);
                    return Effect.forEach(stated, ([id, name, target, raw]) => Effect.map(Effect.all([decode(raw), Effect.fromNullishOr(projectGraph.nodes[name])]), ([decoded, project]) => ({ id, target, options: decoded, project })))
                        .pipe(
                            Effect.map((tasks) => body(tasks, context)),
                            Stream.unwrap,
                            Stream.tap(({ result }) => (singleTask && String.isNonEmpty(result.terminalOutput) ? Console.log(result.terminalOutput) : Effect.void)),
                            Stream.map(({ task, result }) => ({ task, result, success: result.success })),
                            Stream.mapError(Runtime.normalizeError),
                            Stream.provide(Runtime.layer),
                            Stream.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()),
                            Stream.toReadableStream(),
                        )
                        .values();
                },
                { options },
            );
        },
        Command,
        Step,
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        cwd: defaulted(Schema.String, '.', 'Working directory relative to the workspace root'),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths declared as task outputs via {options.outputs.<n>}' }),
        env: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables supplied to the commands' }).pipe(Schema.optionalKey),
        defaulted,
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { executor };
