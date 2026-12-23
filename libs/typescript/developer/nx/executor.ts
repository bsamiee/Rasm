import { parseArgs } from 'node:util';
import type { ExecutorContext, ProjectGraphProjectNode, TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createTaskId } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, type Layer, Predicate, Pull, Record, Result, Schema, SchemaAST, Stream, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { Runtime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type ExecutorOptions = Schema.Decoder<object> & { readonly fields: Record.ReadonlyRecord<string, Schema.Top> };
type Launched = { readonly spawner: ChildProcessSpawner.ChildProcessSpawner['Service']; readonly seed: number | undefined; readonly channels: readonly string[] | undefined };
type TaskContext = ExecutorContext & { readonly launch?: Launched };
type LaunchTask = { readonly id: string; readonly target: string; readonly project: ProjectGraphProjectNode; readonly context: ExecutorContext; readonly words: readonly string[]; readonly seed: unknown };
type LaunchPolicy = { readonly prepare: (task: LaunchTask) => Effect.Effect<Launched & { readonly words: readonly string[] }, Error, Runtime['Services']> };

const Run = Schema.Struct({ dryRun: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie))), __unparsed__: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) });
type RunState = typeof Run.Type;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRun = Schema.decodeUnknownEffect(Run);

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
    return Effect.fnUntraced(function* (raw: unknown, context: TaskContext, { id, name, target, policy }: { readonly id: string; readonly name: string; readonly target: string; readonly policy: LaunchPolicy | undefined }) {
        const [stated, base, project, spawner] = yield* Effect.all([decode(raw), decodeRun(raw), Effect.fromNullishOr(context.projectGraph.nodes[name]), ChildProcessSpawner.ChildProcessSpawner]);
        const inherited = { spawner, seed: undefined, channels: undefined, ...context.launch, words: base.__unparsed__ };
        const { words, ...launch } = context.launch !== undefined || policy === undefined ? inherited : yield* policy.prepare({ id, target, project, context, words: base.__unparsed__, seed: Predicate.hasProperty(raw, 'seed') ? raw.seed : undefined });
        const { tokens } = parseArgs({ args: [...words], options: flags, strict: false, allowNegative: true, tokens: true });
        const consumed = new Set(Array.filterMap(tokens, (t) => (t.kind === 'option' && Object.hasOwn(flags, t.name) ? Result.succeed(t) : Result.failVoid)).flatMap(({ index, inlineValue }) => (inlineValue === false ? [index, index + 1] : [index])));
        return { project, launch, options: { ...stated, dryRun: base.dryRun, __unparsed__: words.filter((_, index) => !consumed.has(index)) } };
    });
};

// Executor of tasks without a launch policy, and the same one preparing that policy first
const launchable = <S, F extends object>(options: S, make: (policy: LaunchPolicy | undefined) => F) => Object.assign(make(undefined), { options, with: (policy: LaunchPolicy) => Object.assign(make(policy), { options }) });

const defaulted = <S extends Schema.Top>(schema: S, fallback: S['Type'] & S['Rebuild']['Encoded'], description?: string) => schema.annotate({ ...(description !== undefined && { description }), default: fallback }).pipe(Schema.withDecodingDefaultKey<S['Rebuild']>(Effect.succeed(fallback)));

const executor = Object.assign(
    <S extends ExecutorOptions>(
        options: S,
        body: (
            stated: S['Type'] & RunState,
            context: ExecutorContext & {
                readonly launch: Launched;
                readonly project: ProjectGraphProjectNode;
                readonly files: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly sources: Effect.Effect<readonly string[], Cause.NoSuchElementError>;
                readonly outputs: (target: string) => Effect.Effect<readonly string[], Cause.NoSuchElementError>;
            },
        ) => Effect.fn.Return<unknown, Error | readonly Error[] | Cause.Done<string>, Runtime['Services']>,
    ) => {
        const decode = decodeOptions(options);
        const operate = Effect.fnUntraced(body);
        return launchable(options, (policy) =>
            Effect.fnUntraced(
                function* (raw: unknown, context: TaskContext) {
                    const { configurationName, projectGraph, root, projectName = '' } = context;
                    const target = yield* Effect.fromNullishOr(context.targetName);
                    const { project, launch, options: decoded } = yield* decode(raw, context, { id: createTaskId(projectName, target, configurationName), name: projectName, target, policy });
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
                    yield* Pull.catchDone(operate(decoded, { ...context, project, files, sources, outputs, launch }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner)), Console.log);
                    return { success: true };
                },
                (effect) => Runtime(effect),
            ),
        );
    },
    {
        batch: <S extends ExecutorOptions>(
            options: S,
            body: (
                tasks: readonly { readonly id: string; readonly target: string; readonly options: S['Type'] & RunState; readonly project: ProjectGraphProjectNode; readonly launch: Launched }[],
                context: ExecutorContext,
            ) => Stream.Stream<BatchExecutorTaskResult, Error | readonly Error[], Layer.Success<typeof Runtime.layer>>,
        ) => {
            const decode = decodeOptions(options);
            return launchable(options, (policy) => (...call: readonly [raw: unknown, context: TaskContext] | readonly [graph: TaskGraph, raw: Record.ReadonlyRecord<string, unknown>, overrides: unknown, context: ExecutorContext]) => {
                const singleTask = call.length === 2;
                const context: TaskContext = call.length === 2 ? call[1] : { ...call[3], taskGraph: call[0] };
                const { projectName = '', targetName = '', configurationName } = context;
                const stated = call.length === 2 ? [{ id: createTaskId(projectName, targetName, configurationName), name: projectName, target: targetName, raw: call[0] }] : Record.values(call[0].tasks).map(({ id, target: { project, target } }) => ({ id, name: project, target, raw: call[1][id] }));
                return Effect.forEach(stated, ({ raw, ...task }) => Effect.map(decode(raw, context, { ...task, policy }), (decoded) => ({ ...Struct.pick(task, ['id', 'target']), ...decoded })))
                    .pipe(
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
            });
        },
        defaulted,
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        cwd: defaulted(Schema.String, '.', 'Working directory relative to the workspace root'),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths declared as task outputs via {options.outputs.<n>}' }),
        env: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables supplied to the commands' }).pipe(Schema.optionalKey),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { executor };
