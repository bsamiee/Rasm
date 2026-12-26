import { parseArgs, type ParseArgsOptionsConfig } from 'node:util';
import { type ExecutorContext, hashArray, type ProjectGraphProjectNode, type TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createTaskId } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, flow, Function, type Layer, Option, Predicate, Pull, Record, Result, Schema, SchemaAST, Stream, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import type { Launch } from '#/launch';
import { NxRuntime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type ExecutorOptions = Schema.Decoder<object> & { readonly fields: Record.ReadonlyRecord<string, Schema.Top> };

const Positive = Schema.Int.check(Schema.isGreaterThan(0));
const Shard = Schema.Struct({
    shard: Schema.TemplateLiteralParser([Positive, '/', Positive])
        .check(Schema.makeFilter(([index, , count]) => index <= count, { expected: 'a shard among those it counts' }))
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed('1/1'))),
});
type Launched = { readonly spawner: ChildProcessSpawner.ChildProcessSpawner['Service']; readonly seed: number | undefined; readonly channels: readonly string[] | undefined } & typeof Shard.Type;
type TaskContext = ExecutorContext & { readonly launch?: Launched };
type TaskReference = { readonly id: string; readonly name: string; readonly target: string; readonly configuration: string | undefined };

const withDefault = <S extends Schema.Top>(schema: S, fallback: S['Type'] & S['Rebuild']['Encoded'], description?: string) => schema.annotate({ ...(description !== undefined && { description }), default: fallback }).pipe(Schema.withDecodingDefaultKey<S['Rebuild']>(Effect.succeed(fallback)));

const Run = Schema.Struct({ __unparsed__: withDefault(Schema.Array(Schema.String), []) });
type RunState = typeof Run.Type;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRun = Schema.decodeUnknownEffect(Run);
const decodeShard = Schema.decodeUnknownResult(Shard);
const decodePolicy = Schema.decodeUnknownOption(Schema.Struct({ module: Schema.NonEmptyString, randomSeed: Schema.optionalKey(Schema.Unknown) }));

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
    const flags = Record.fromEntries(Record.toEntries(options.fields).flatMap(([k, s]) => [k, String.kebabCase(k)].map((name) => [name, { type: isBooleanAst(SchemaAST.toEncoded(s.ast)) ? ('boolean' as const) : ('string' as const) }] as const)));
    return Effect.fnUntraced(function* (raw: unknown, context: TaskContext, { id, name, target }: TaskReference) {
        const [decoded, base, shard, project, spawner] = yield* Effect.all([decode(raw), decodeRun(raw), Effect.fromResult(decodeShard(raw)), Effect.fromNullishOr(context.projectGraph.nodes[name]), ChildProcessSpawner.ChildProcessSpawner]);
        const policy = Option.filter(decodePolicy(project.data.targets?.[target]?.metadata?.['launch']), () => context.launch === undefined);
        const own: ParseArgsOptionsConfig = { ...flags, shard: { type: 'string' }, ...(Option.exists(policy, ({ randomSeed }) => randomSeed !== undefined) && { seed: { type: 'string' } }) };
        const { tokens, values } = parseArgs({ args: [...base.__unparsed__], options: own, strict: false, allowNegative: true, tokens: true });
        const ownIndices = new Set(tokens.flatMap((token) => (token.kind === 'option' && Object.hasOwn(own, token.name) ? Array.range(token.index, token.index + Number(token.inlineValue === false)) : [])));
        const { seedArgs, ...launch } = yield* Option.match(policy, {
            onNone: () => Effect.succeed({ spawner, seed: undefined, channels: undefined, ...context.launch, seedArgs: Array.empty<string>() }),
            onSome: ({ module }) => Effect.promise((): Promise<{ readonly Launch: typeof Launch }> => import(module)).pipe(Effect.flatMap((loaded) => loaded.Launch.prepare({ id, target, project, context, seed: (Predicate.hasProperty(raw, 'seed') ? raw.seed : undefined) ?? values['seed'] }))),
        });
        return { project, launch: { ...launch, ...shard }, options: { ...decoded, __unparsed__: [...seedArgs, ...base.__unparsed__.filter((_, index) => !ownIndices.has(index))] } };
    });
};

const resultElsewhere = ({ projectGraph }: Pick<ExecutorContext, 'projectGraph'>, graph: TaskGraph | undefined, task: TaskReference, raw: unknown, isSharded: Predicate.Predicate<unknown>) => {
    const placementOf = (project: string, target: string, configuration?: string) => NxWorkspace.placement(projectGraph.nodes[project]?.data.targets?.[target]?.metadata, configuration);
    const { runsOn, platforms } = placementOf(task.name, task.target, task.configuration);
    const dependencyIds = new Set([graph?.dependencies ?? {}, graph?.continuousDependencies ?? {}].flatMap((edges) => Record.values(edges).flat().map(Struct.get('id'))));
    const requested = Array.match(Record.values(graph?.tasks ?? {}), { onEmpty: () => [{ project: task.name, target: task.target, configuration: task.configuration }], onNonEmpty: (tasks) => tasks.filter(({ id }) => !dependencyIds.has(id)).map(Struct.get('target')) });
    const result: BatchExecutorTaskResult['result'] = { success: !requested.every(({ project, target, configuration }) => placementOf(project, target, configuration).runsOn === 'none'), terminalOutput: `row: ${task.id}\nruns on: ${platforms.join(', ')}\n` };
    const otherShardResult = Result.getSuccess(decodeShard(raw)).pipe(
        Option.map(({ shard: [index, , count] }) => ({ index, count, whole: 1 + Number(BigInt(hashArray([task.id])) % BigInt(count)) })),
        Option.filter(({ index, whole }) => whole !== index && !isSharded(raw)),
        Option.map(({ whole, count }): typeof result => ({ success: true, terminalOutput: `row: ${task.id}\nruns on shard: ${whole}/${count}\n` })),
    );
    return runsOn === 'own' ? otherShardResult : Option.some(result);
};

const runOrHandBack = (root: string, metadata: unknown) => {
    const receiver = Option.filter(NxWorkspace.callerOnPlatform(root), () => NxWorkspace.placement(metadata).local);
    return Effect.fnUntraced(function* <A, E, R, E2, R2>(here: Effect.Effect<A, E, R>, act: Effect.Effect<Parameters<Option.Option.Value<typeof receiver>['run']>[0], E2, R2>) {
        yield* Option.match(receiver, { onNone: () => Effect.asVoid(here), onSome: (caller) => Effect.flatMap(act, caller.run) });
    });
};

const executor = Object.assign(
    <S extends ExecutorOptions>(
        options: S,
        body: (
            decoded: S['Type'] & RunState,
            context: ExecutorContext & {
                readonly launch: Launched;
                readonly parallel: number;
                readonly project: ProjectGraphProjectNode;
                readonly host: ReturnType<typeof runOrHandBack>;
                readonly files: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly sources: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly outputs: (target: string) => Effect.Effect<readonly string[], Cause.NoSuchElementError>;
            },
        ) => Effect.fn.Return<unknown, Error | readonly Error[] | Cause.Done<string>, NxRuntime['Services']>,
    ) => {
        const decode = decodeOptions(options);
        const operate = Effect.fnUntraced(body);
        const perform = Effect.fnUntraced(function* (raw: unknown, context: TaskContext, task: TaskReference) {
            const { configurationName, projectGraph, root } = context;
            const { target } = task;
            const { project, launch, options: decoded } = yield* decode(raw, context, task);
            const inspector = yield* Effect.cached(
                Effect.gen(function* () {
                    const { HashPlanInspector } = yield* Effect.promise(() => import('nx/src/hasher/hash-plan-inspector'));
                    const planInspector = new HashPlanInspector(projectGraph, root, context.nxJsonConfiguration);
                    yield* Effect.promise(() => planInspector.init());
                    return planInspector;
                }),
            );
            const outputs = Effect.fnUntraced(function* (of: string) {
                const id = createTaskId(project.name, of, configurationName);
                const inspected = (yield* inspector).inspectTaskInputs({ project: project.name, target: of, ...(configurationName !== undefined && { configuration: configurationName }) });
                const outputFiles = inspected[id]?.depOutputs ?? [];
                const dependencies = (project.data.targets?.[of]?.inputs ?? []).some(Predicate.hasProperty('dependentTasksOutputFiles')) ? Array.difference(Record.keys(inspected), [id]) : [];
                return outputFiles.length > 0 || dependencies.length === 0 ? outputFiles.toSorted() : yield* new Cause.NoSuchElementError(`dependentTasksOutputFiles of ${id} from ${dependencies.join(' ')}`);
            });
            const files = outputs(target);
            const sources = Effect.filterOrElse(files, Array.isReadonlyArrayNonEmpty, () =>
                Effect.gen(function* () {
                    const { createProjectFileMapUsingProjectGraph } = yield* Effect.promise(() => import('@nx/devkit'));
                    return ((yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)))[project.name] ?? []).map(Struct.get('file'));
                }),
            );
            yield* Pull.catchDone(
                operate(decoded, { ...context, project, files, sources, outputs, launch, host: runOrHandBack(root, project.data.targets?.[target]?.metadata), parallel: NxWorkspace.parallel() }).pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner),
                    Effect.provideService(NxWorkspace.Current, root),
                ),
                Console.log,
            );
            return { success: true };
        });
        return Object.assign(
            Effect.fnUntraced(
                function* (raw: unknown, context: TaskContext) {
                    const { configurationName, projectName = '' } = context;
                    const target = yield* Effect.fromNullishOr(context.targetName);
                    const task = { id: createTaskId(projectName, target, configurationName), name: projectName, target, configuration: configurationName };
                    return yield* Option.match(resultElsewhere(context, context.taskGraph, task, raw, Function.constFalse), { onNone: () => perform(raw, context, task), onSome: ({ success, terminalOutput }) => Effect.as(Console.log(terminalOutput), { success }) });
                },
                (effect) => NxRuntime(effect),
            ),
            { options },
        );
    },
    {
        batch: <S extends ExecutorOptions>(
            options: S,
            body: (
                tasks: readonly { readonly id: string; readonly target: string; readonly options: S['Type'] & RunState; readonly project: ProjectGraphProjectNode; readonly launch: Launched }[],
                context: ExecutorContext & { readonly parallel: number; readonly requested: TaskGraph['tasks'] },
            ) => Stream.Stream<BatchExecutorTaskResult, Error | readonly Error[], Layer.Success<typeof NxRuntime.layer>>,
            isSharded: Predicate.Predicate<S['Type']> = Function.constFalse,
        ) => {
            const decode = decodeOptions(options);
            const sharded = flow(Schema.decodeUnknownOption(options), Option.exists(isSharded));
            return Object.assign(
                (...call: readonly [raw: unknown, context: TaskContext] | readonly [graph: TaskGraph, raw: Record.ReadonlyRecord<string, unknown>, overrides: unknown, context: ExecutorContext]) => {
                    const singleTask = call.length === 2;
                    const planned = call.length === 2 ? call[1].taskGraph : call[3].taskGraph;
                    const context: TaskContext = call.length === 2 ? call[1] : { ...call[3], taskGraph: call[0] };
                    const { projectName = '', targetName = '', configurationName } = context;
                    const references =
                        call.length === 2
                            ? [{ id: createTaskId(projectName, targetName, configurationName), name: projectName, target: targetName, configuration: configurationName, raw: call[0] }]
                            : Record.values(call[0].tasks).map(({ id, target: { project, target, configuration } }) => ({ id, name: project, target, configuration, raw: call[1][id] }));
                    const [running, skipped] = Array.partition(references, (task) => Option.match(resultElsewhere(context, planned, task, task.raw, sharded), { onNone: () => Result.succeed(task), onSome: (result) => Result.fail({ task: task.id, result }) }));
                    return Effect.forEach(running, ({ raw, ...task }) => Effect.map(decode(raw, context, task), (decoded) => ({ ...Struct.pick(task, ['id', 'target']), ...decoded })), { concurrency: 'unbounded' })
                        .pipe(
                            Effect.map(
                                Array.match({
                                    onEmpty: () => Stream.empty,
                                    onNonEmpty: (tasks) => {
                                        const results = body(tasks, { ...context, parallel: NxWorkspace.parallel(), requested: planned?.tasks ?? {} }).pipe(Stream.provideService(NxWorkspace.Current, context.root));
                                        return Predicate.isTupleOf(tasks, 1) ? Stream.provideService(results, ChildProcessSpawner.ChildProcessSpawner, tasks[0].launch.spawner) : results;
                                    },
                                }),
                            ),
                            Stream.unwrap,
                            Stream.merge(Stream.fromIterable(skipped)),
                            Stream.tap(({ result }) => ((singleTask || result.status === 'skipped') && String.isNonEmpty(result.terminalOutput) ? Console.log(result.terminalOutput) : Effect.void)),
                            Stream.map(({ task, result }) => ({ task, result, success: result.success })),
                            NxRuntime.batch,
                        )
                        .values();
                },
                { options },
            );
        },
        withDefault,
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.withDecodingDefaultKey(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie))),
        cwd: withDefault(Schema.String, '.', 'Working directory relative to the workspace root'),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths declared as task outputs via {options.outputs.<n>}' }),
        env: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables supplied to the commands' }).pipe(Schema.optionalKey),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { executor };
