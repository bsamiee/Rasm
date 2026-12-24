import { parseArgs, type ParseArgsOptionsConfig } from 'node:util';
import type { ExecutorContext, ProjectGraphProjectNode, TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createTaskId } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, type Layer, Option, Predicate, Pull, Record, Schema, SchemaAST, Stream, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import type { Launch } from '#/launch';
import { Runtime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type ExecutorOptions = Schema.Decoder<object> & { readonly fields: Record.ReadonlyRecord<string, Schema.Top> };
type Launched = { readonly spawner: ChildProcessSpawner.ChildProcessSpawner['Service']; readonly seed: number | undefined; readonly channels: readonly string[] | undefined };
type TaskContext = ExecutorContext & { readonly launch?: Launched };

const defaulted = <S extends Schema.Top>(schema: S, fallback: S['Type'] & S['Rebuild']['Encoded'], description?: string) => schema.annotate({ ...(description !== undefined && { description }), default: fallback }).pipe(Schema.withDecodingDefaultKey<S['Rebuild']>(Effect.succeed(fallback)));

const Run = Schema.Struct({ __unparsed__: defaulted(Schema.Array(Schema.String), []) });
type RunState = typeof Run.Type;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRun = Schema.decodeUnknownEffect(Run);
const decodePolicy = Schema.decodeUnknownOption(Schema.Struct({ module: Schema.NonEmptyString, sampling: Schema.optionalKey(Schema.Unknown) }));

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
    return Effect.fnUntraced(function* (raw: unknown, context: TaskContext, { id, name, target }: { readonly id: string; readonly name: string; readonly target: string }) {
        const [stated, base, project, spawner] = yield* Effect.all([decode(raw), decodeRun(raw), Effect.fromNullishOr(context.projectGraph.nodes[name]), ChildProcessSpawner.ChildProcessSpawner]);
        const policy = Option.filter(decodePolicy(project.data.targets?.[target]?.metadata?.['launch']), () => context.launch === undefined);
        const own: ParseArgsOptionsConfig = { ...flags, ...(Option.exists(policy, ({ sampling }) => sampling !== undefined) && { seed: { type: 'string' } }) };
        const { tokens, values } = parseArgs({ args: [...base.__unparsed__], options: own, strict: false, allowNegative: true, tokens: true });
        const taken = new Set(tokens.flatMap((token) => (token.kind === 'option' && Object.hasOwn(own, token.name) ? Array.range(token.index, token.index + Number(token.inlineValue === false)) : [])));
        const { sampled, ...launch } = yield* Option.match(policy, {
            onNone: () => Effect.succeed({ spawner, seed: undefined, channels: undefined, ...context.launch, sampled: Array.empty<string>() }),
            onSome: ({ module }) => Effect.promise((): Promise<{ readonly Launch: typeof Launch }> => import(module)).pipe(Effect.flatMap((loaded) => loaded.Launch.prepare({ id, target, project, context, seed: (Predicate.hasProperty(raw, 'seed') ? raw.seed : undefined) ?? values['seed'] }))),
        });
        return { project, launch, options: { ...stated, __unparsed__: [...sampled, ...base.__unparsed__.filter((_, index) => !taken.has(index))] } };
    });
};

const executor = Object.assign(
    <S extends ExecutorOptions>(
        options: S,
        body: (
            stated: S['Type'] & RunState,
            context: ExecutorContext & {
                readonly launch: Launched;
                readonly parallel: number;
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
                function* (raw: unknown, context: TaskContext) {
                    const { configurationName, projectGraph, root, projectName = '' } = context;
                    const target = yield* Effect.fromNullishOr(context.targetName);
                    const { project, launch, options: decoded } = yield* decode(raw, context, { id: createTaskId(projectName, target, configurationName), name: projectName, target });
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
                        const dependencies = (project.data.targets?.[of]?.inputs ?? []).some(Predicate.hasProperty('dependentTasksOutputFiles')) ? Array.difference(Record.keys(inspected), [id]) : [];
                        return written.length > 0 || dependencies.length === 0 ? written.toSorted() : yield* new Cause.NoSuchElementError(`dependentTasksOutputFiles of ${id} from ${dependencies.join(' ')}`);
                    });
                    const files = outputs(target);
                    const sources = Effect.filterOrElse(files, Array.isReadonlyArrayNonEmpty, () =>
                        Effect.gen(function* () {
                            const { createProjectFileMapUsingProjectGraph } = yield* Effect.promise(() => import('@nx/devkit'));
                            return ((yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)))[project.name] ?? []).map(Struct.get('file'));
                        }),
                    );
                    yield* Pull.catchDone(operate(decoded, { ...context, project, files, sources, outputs, launch, parallel: NxWorkspace.parallel() }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner)), Console.log);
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
                tasks: readonly { readonly id: string; readonly target: string; readonly options: S['Type'] & RunState; readonly project: ProjectGraphProjectNode; readonly launch: Launched }[],
                context: ExecutorContext & { readonly parallel: number },
            ) => Stream.Stream<BatchExecutorTaskResult, Error | readonly Error[], Layer.Success<typeof Runtime.layer>>,
        ) => {
            const decode = decodeOptions(options);
            return Object.assign(
                (...call: readonly [raw: unknown, context: TaskContext] | readonly [graph: TaskGraph, raw: Record.ReadonlyRecord<string, unknown>, overrides: unknown, context: ExecutorContext]) => {
                    const singleTask = call.length === 2;
                    const context: TaskContext = call.length === 2 ? call[1] : { ...call[3], taskGraph: call[0] };
                    const { projectName = '', targetName = '', configurationName } = context;
                    const stated = call.length === 2 ? [{ id: createTaskId(projectName, targetName, configurationName), name: projectName, target: targetName, raw: call[0] }] : Record.values(call[0].tasks).map(({ id, target: { project, target } }) => ({ id, name: project, target, raw: call[1][id] }));
                    return Effect.forEach(stated, ({ raw, ...task }) => Effect.map(decode(raw, context, task), (decoded) => ({ ...Struct.pick(task, ['id', 'target']), ...decoded })), { concurrency: 'unbounded' })
                        .pipe(
                            Effect.map((tasks) => {
                                const results = body(tasks, { ...context, parallel: NxWorkspace.parallel() });
                                return Predicate.isTupleOf(tasks, 1) ? Stream.provideService(results, ChildProcessSpawner.ChildProcessSpawner, tasks[0].launch.spawner) : results;
                            }),
                            Stream.unwrap,
                            Stream.tap(({ result }) => ((singleTask || result.status === 'skipped') && String.isNonEmpty(result.terminalOutput) ? Console.log(result.terminalOutput) : Effect.void)),
                            Stream.map(({ task, result }) => ({ task, result, success: result.success })),
                            Runtime.batch,
                        )
                        .values();
                },
                { options },
            );
        },
        defaulted,
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.withDecodingDefaultKey(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie))),
        cwd: defaulted(Schema.String, '.', 'Working directory relative to the workspace root'),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths declared as task outputs via {options.outputs.<n>}' }),
        env: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables supplied to the commands' }).pipe(Schema.optionalKey),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { executor };
