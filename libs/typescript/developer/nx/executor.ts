import { homedir } from 'node:os';
import { relative, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs } from 'node:util';
import type { ExecutorContext, ProjectGraphProjectNode, TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createTaskId, getExecutorInformation, parseExecutor } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, FileSystem, Function, type Layer, Option, Path, PathFilter, Predicate, Pull, Record, Result, Schema, SchemaAST, SchemaTransformation, Stream, String, Struct } from 'effect';
import { ChildProcessSpawner, CommandLine } from 'effect/process';
import { npmRunPathEnv } from 'npm-run-path';
import { combineOptionsForExecutor } from 'nx/src/devkit-internals';
import { cacheDirectoryForWorkspace, sharedDataDirectory } from 'nx/src/utils/cache-directory';
import { Launch } from '#/launch';
import { Runtime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type ExecutorOptions = Schema.Decoder<object> & { readonly fields: Record.ReadonlyRecord<string, Schema.Top> };
type TaskContext = ExecutorContext & { readonly launch?: Effect.Success<ReturnType<typeof Launch.prepare>> };

const Run = Schema.Struct({ dryRun: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie))), __unparsed__: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) });
type RunState = typeof Run.Type;

class ExecutorCommand extends Schema.Opaque<ExecutorCommand>()(
    Schema.Struct({ command: Schema.NonEmptyArray(Schema.String), cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), forwardAllArgs: Schema.optionalKey(Schema.Boolean), when: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey) }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), ExecutorCommand]).pipe(Schema.decodeTo(ExecutorCommand, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly run = Effect.fnUntraced(function* (stated: ExecutorCommand, options: { readonly root: string; readonly cwd: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly dryRun: boolean; readonly __unparsed__: readonly string[] }) {
        const argv = (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command;
        const cwd = resolve(options.root, stated.cwd ?? options.cwd);
        const spawned = { cwd, env: npmRunPathEnv({ cwd, env: { ...process.env, ...options.env, ...stated.env } }) };
        const when = Option.fromUndefinedOr(stated.when);
        yield* options.dryRun
            ? Console.log(`would run: ${CommandLine.display(argv)}${Option.match(when, { onNone: () => '', onSome: (probe) => ` when ${CommandLine.display(probe)} succeeds` })}`)
            : Effect.gen(function* () {
                  const { run } = yield* Effect.promise(() => import('@rasm/process/child/run'));
                  const allowed = yield* Option.match(when, {
                      onNone: () => Effect.succeed(true),
                      onSome: (probe) =>
                          run(probe, spawned).pipe(
                              Effect.as(true),
                              Effect.catchTag('ExitError', ({ message }) => Effect.as(Console.log(`skipped: ${CommandLine.display(argv)}, ${message}`), false)),
                          ),
                  });
                  yield* Effect.when(run(argv, { ...spawned, stdout: 'inherit', stderr: 'inherit' }), Effect.succeed(allowed));
              });
    });
}

const Options = Schema.Record(Schema.String, Schema.Unknown);

class ExecutorStep extends Schema.Opaque<ExecutorStep>()(Schema.Struct({ executor: Schema.NonEmptyString, options: Options.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))), forwardAllArgs: Schema.optionalKey(Schema.Boolean), seedFlags: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) })) {
    static readonly run = Effect.fnUntraced(function* (stated: ExecutorStep, { context, dryRun, __unparsed__ }: { readonly context: TaskContext; readonly dryRun: boolean; readonly __unparsed__: readonly string[] }) {
        const [provider, name] = parseExecutor(stated.executor);
        const { implementationFactory, schema } = getExecutorInformation(provider, name, context.root, context.projectsConfigurations.projects);
        const combined = yield* decodeStepOptions(combineOptionsForExecutor(dryRun ? { dryRun: true } : {}, undefined, { options: stated.options }, schema, context.projectName ?? null, relative(context.root, context.cwd), context.isVerbose));
        const args = [...(context.launch?.seed === undefined ? [] : (stated.seedFlags ?? []).map((flag) => `${flag}=${context.launch?.seed}`)), ...((stated.forwardAllArgs ?? true) ? __unparsed__ : [])];
        const forwarded = Array.isReadonlyArrayNonEmpty(args) ? { ...combined, __unparsed__: args } : combined;
        const failed = (cause?: unknown) => new Cause.UnknownError(cause, `${stated.executor} failed for ${context.projectName ?? context.root}`);
        const outcomes = yield* Effect.try({
            try: () => {
                const produced = implementationFactory()(forwarded, { ...context, target: { ...context.target, executor: stated.executor, options: forwarded } });
                return Symbol.asyncIterator in produced ? Stream.fromAsyncIterable(produced, failed) : Stream.fromEffect(Effect.tryPromise({ try: () => produced, catch: failed }));
            },
            catch: failed,
        }).pipe(Stream.unwrap, Stream.runCollect);
        return outcomes.every(({ success }) => success) ? undefined : yield* failed();
    });
    static readonly Entry = Schema.Union([ExecutorCommand.Entry, ExecutorStep]);
    static readonly perform = Effect.fnUntraced(function* (entry: ExecutorCommand | ExecutorStep, options: Parameters<typeof ExecutorCommand.run>[1] & Parameters<typeof ExecutorStep.run>[1]) {
        return yield* isStep(entry) ? ExecutorStep.run(entry, options) : Effect.asVoid(ExecutorCommand.run(entry, options));
    });
}

class ExecutorFolder extends Schema.Opaque<ExecutorFolder>()(Schema.Struct({ variable: Schema.String, directory: Schema.optionalKey(Schema.String), home: Schema.optionalKey(Schema.String) })) {
    static readonly remove = Effect.fnUntraced(function* (paths: readonly string[], { root, dryRun }: { readonly root: string; readonly dryRun: boolean }) {
        const fs = yield* FileSystem.FileSystem;
        const [, unremoved] = yield* Effect.partition(paths, (at) => (dryRun ? Console.log(`would remove: ${at}`) : Effect.andThen(fs.remove(resolve(root, at), { recursive: true, force: true }), Console.log(`removed: ${at}`))), { concurrency: 'unbounded' });
        return unremoved;
    });
    static readonly empty = Effect.fnUntraced(function* (folders: readonly ExecutorFolder[], { root, project, projectGraph, dryRun }: Pick<ExecutorContext, 'root' | 'projectGraph'> & { readonly project: ProjectGraphProjectNode; readonly dryRun: boolean }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const named = yield* Effect.forEach(folders, ({ variable, directory = '.', home }) =>
            Config.option(Config.NonEmptyString(variable)).pipe(Config.map(Option.match({ onSome: (base) => path.resolveWithin(base, directory), onNone: () => Option.flatMap(Option.fromUndefinedOr(home), (rel) => path.resolveWithin(homedir(), rel)) }))),
        );
        const owned = new Set([
            cacheDirectoryForWorkspace(root),
            NxWorkspace.dataDirectory(root),
            sharedDataDirectory(root, 'cache'),
            sharedDataDirectory(root, 'workspace-data'),
            ...Record.values(projectGraph.nodes)
                .filter(({ name }) => name !== project.name)
                .map(({ data }) => path.resolve(root, data.root)),
        ]);
        const requested = new Set(Array.getSomes(named));
        const roots = [...requested].filter((folder) => !owned.has(folder) && NxWorkspace.ancestors(folder).every((at) => !owned.has(at) && !requested.has(at)));
        const kept = new Set([...owned].flatMap(NxWorkspace.ancestorsOrSelf));
        const [listed, unread] = yield* Effect.partition(
            roots,
            (folder) => {
                const absolute = (entry: string) => path.join(folder, entry);
                const descend = (at: string) => at === folder || (kept.has(at) && !owned.has(at));
                const entries = PathFilter.include({
                    match: (entry) => {
                        const at = absolute(entry);
                        return !kept.has(at) && descend(path.dirname(at));
                    },
                    matchesBelow: (directory) => descend(absolute(directory)),
                });
                return fs.glob(PathFilter.select([entries]), { root: folder }).pipe(Effect.map(Array.map(absolute)));
            },
            { concurrency: 'unbounded' },
        );
        return [...unread, ...(yield* ExecutorFolder.remove(listed.flat(), { root, dryRun }))];
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStepOptions = Schema.decodeUnknownEffect(Options);
const decodeRun = Schema.decodeUnknownEffect(Run);

const isStep = Schema.is(ExecutorStep);

const isBooleanAst = (ast: SchemaAST.AST): boolean =>
    SchemaAST.isBoolean(ast) ||
    (SchemaAST.isSuspend(ast) && isBooleanAst(ast.thunk())) ||
    (SchemaAST.isUnion(ast) &&
        Array.match(
            ast.types.filter((m) => !SchemaAST.isUndefined(m)),
            { onEmpty: () => false, onNonEmpty: (ms) => ms.every(isBooleanAst) },
        ));

const decodeOptions = <S extends ExecutorOptions>(options: S) => {
    const decode = Schema.decodeUnknownEffect(options);
    const entries = Record.toEntries({ ...Run.fields, ...options.fields }).filter(([k]) => k !== '__unparsed__');
    const flags = Record.fromEntries(entries.flatMap(([k, s]) => [k, String.kebabCase(k)].map((name) => [name, { type: isBooleanAst(SchemaAST.toEncoded(s.ast)) ? ('boolean' as const) : ('string' as const) }] as const)));
    return Effect.fnUntraced(function* (raw: unknown, context: TaskContext, name: string, target: string, id: string) {
        const [stated, base, project] = yield* Effect.all([decode(raw), decodeRun(raw), Effect.fromNullishOr(context.projectGraph.nodes[name])]);
        const recognized = { ...flags, seed: { type: 'string' as const } };
        const { tokens, values } = parseArgs({ args: [...base.__unparsed__], options: recognized, strict: false, allowNegative: true, tokens: true });
        const launch = context.launch ?? (yield* Launch.prepare(context, project, target, id, Predicate.hasProperty(raw, 'seed') ? raw.seed : values.seed));
        const known = context.launch === undefined && launch.seed !== undefined ? recognized : flags;
        const consumed = new Set(Array.filterMap(tokens, (t) => (t.kind === 'option' && Object.hasOwn(known, t.name) ? Result.succeed(t) : Result.failVoid)).flatMap(({ index, inlineValue }) => (inlineValue === false ? [index, index + 1] : [index])));
        const forwarded = base.__unparsed__.filter((_, index) => !consumed.has(index));
        const __unparsed__ = context.launch === undefined ? [...launch.flags, ...forwarded] : forwarded;
        return { project, launch, seed: launch.seed, options: { ...stated, dryRun: base.dryRun, __unparsed__ } };
    });
};

const defaulted = <S extends Schema.Top>(schema: S, fallback: S['Type'] & S['Rebuild']['Encoded'], description?: string) => schema.annotate({ ...(description !== undefined && { description }), default: fallback }).pipe(Schema.withDecodingDefaultKey<S['Rebuild']>(Effect.succeed(fallback)));

const executor = Object.assign(
    <S extends ExecutorOptions>(
        options: S,
        body: (
            stated: S['Type'] & RunState,
            context: TaskContext & {
                readonly project: ProjectGraphProjectNode;
                readonly files: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly sources: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly outputs: (target: string) => Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly seed: number | undefined;
            },
        ) => Effect.fn.Return<unknown, Error | readonly Error[] | Cause.Done<string>, Runtime['Services']>,
    ) => {
        const decode = decodeOptions(options);
        const operate = Effect.fnUntraced(body);
        return Object.assign(
            Effect.fnUntraced(
                function* (raw: unknown, context: TaskContext) {
                    const { configurationName, projectGraph, root, projectName = '' } = context;
                    const target = yield* Effect.fromNullishOr(context.targetName);
                    const { project, launch, seed, options: decoded } = yield* decode(raw, context, projectName, target, createTaskId(projectName, target, configurationName));
                    const inspector = yield* Effect.cached(
                        Effect.gen(function* () {
                            const { HashPlanInspector } = yield* Effect.promise(() => import('nx/src/hasher/hash-plan-inspector'));
                            const held = new HashPlanInspector(projectGraph, root, context.nxJsonConfiguration);
                            yield* Effect.promise(() => held.init());
                            return held;
                        }),
                    );
                    const outputs = Effect.fnUntraced(function* (of: string) {
                        const id = createTaskId(project.name, of, configurationName);
                        const inspected = (yield* inspector).inspectTaskInputs({ project: project.name, target: of, ...(configurationName !== undefined && { configuration: configurationName }) });
                        const written = inspected[id]?.depOutputs ?? [];
                        const dependencies = Array.difference(Record.keys(inspected), [id]);
                        return written.length > 0 || dependencies.length === 0 ? written.toSorted() : yield* new Cause.NoSuchElementError(`dependentTasksOutputFiles of ${id} from ${dependencies.join(' ')}`);
                    });
                    const files = outputs(target);
                    const sources = Effect.filterOrElse(files, Array.isReadonlyArrayNonEmpty, () =>
                        Effect.gen(function* () {
                            const { createProjectFileMapUsingProjectGraph } = yield* Effect.promise(() => import('@nx/devkit'));
                            return ((yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)))[project.name] ?? []).map(Struct.get('file'));
                        }),
                    );
                    yield* Pull.catchDone(operate(decoded, { ...context, project, files, sources, outputs, launch, seed }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner)), Console.log);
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
            body: (
                tasks: readonly { readonly id: string; readonly target: string; readonly options: S['Type'] & RunState; readonly project: ProjectGraphProjectNode; readonly launch: NonNullable<TaskContext['launch']>; readonly seed: number | undefined }[],
                context: ExecutorContext,
            ) => Stream.Stream<BatchExecutorTaskResult, Error | readonly Error[], Layer.Success<typeof Runtime.layer>>,
        ) => {
            const decode = decodeOptions(options);
            return Object.assign(
                (...call: readonly [raw: unknown, context: ExecutorContext] | readonly [graph: TaskGraph, raw: Record.ReadonlyRecord<string, unknown>, overrides: unknown, context: ExecutorContext]) => {
                    const singleTask = call.length === 2;
                    const context = call.length === 2 ? call[1] : { ...call[3], taskGraph: call[0] };
                    const { projectName = '', targetName = '', configurationName } = context;
                    const stated = call.length === 2 ? [[createTaskId(projectName, targetName, configurationName), projectName, targetName, call[0]] as const] : Record.values(call[0].tasks).map(({ id, target }) => [id, target.project, target.target, call[1][id]] as const);
                    const tasksEffect = Effect.forEach(
                        stated,
                        Effect.fnUntraced(function* ([id, name, target, raw]) {
                            return { id, target, ...(yield* decode(raw, context, name, target, id)) };
                        }),
                    );
                    return (singleTask ? Effect.void : Launch.batch(stated.map(([id]) => id)))
                        .pipe(
                            Effect.andThen(tasksEffect),
                            Effect.map((tasks) => {
                                const results = body(tasks, context);
                                return Predicate.isTupleOf(tasks, 1) ? Stream.provideService(results, ChildProcessSpawner.ChildProcessSpawner, tasks[0].launch.spawner) : results;
                            }),
                            Stream.unwrap,
                            Stream.tap(({ result }) => (singleTask && String.isNonEmpty(result.terminalOutput) ? Console.log(result.terminalOutput) : Effect.void)),
                            Stream.map(({ task, result }) => ({ task, result, success: result.success })),
                            Runtime.batch,
                        )
                        .values();
                },
                { options },
            );
        },
        defaulted,
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        cwd: defaulted(Schema.String, '.', 'Working directory relative to the workspace root'),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths declared as task outputs via {options.outputs.<n>}' }),
        env: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables supplied to the commands' }).pipe(Schema.optionalKey),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { executor, ExecutorCommand, ExecutorFolder, ExecutorStep };
