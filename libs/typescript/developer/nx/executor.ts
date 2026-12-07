import type * as NodeServices from '@effect/platform-node/NodeServices';
import type { ExecutorContext, ProjectGraphProjectNode, TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createTaskId } from '@nx/devkit/internal';
import { Cause, Config, ConfigProvider, Console, Effect, Pull, Record, Schema, type Scope, Stream, String } from 'effect';
import { runtime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type ExecutorOptions = Schema.Decoder<object> & { readonly fields: object };

// --- [MODELS] --------------------------------------------------------------------------

class Run extends Schema.Opaque<Run>()(
    Schema.Struct({
        dryRun: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie))),
        __unparsed__: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = <S extends ExecutorOptions>(options: S) =>
    Effect.fnUntraced(function* (raw: unknown) {
        const [stated, { dryRun, __unparsed__: words }] = yield* Effect.all([Schema.decodeUnknownEffect(options)(raw), Schema.decodeUnknownEffect(Run)(raw)]);
        return { ...stated, dryRun, __unparsed__: words.filter((word) => !('dryRun' in options.fields && /^--(?:no-)?dry-?run(?:=|$)/iu.test(word))) };
    });

const singleExecutor = <S extends ExecutorOptions>(
    options: S,
    body: (
        stated: S['Type'] & Run,
        context: ExecutorContext & {
            readonly project: ProjectGraphProjectNode;
            readonly files: Effect.Effect<readonly string[], Error>;
            readonly outputs: (target: string) => Effect.Effect<readonly string[], Error>;
        },
    ) => Effect.fn.Return<unknown, Error | readonly Error[] | Cause.Done<string>, NodeServices.NodeServices | Scope.Scope>,
) => {
    const [decode, operate] = [decodeOptions(options), Effect.fnUntraced(body)];
    const execute = (raw: unknown, context: ExecutorContext) =>
        runtime(
            Effect.gen(function* () {
                const { configurationName, projectGraph, root } = context;
                const [decoded, project, target] = yield* Effect.all([decode(raw), Effect.fromNullishOr(projectGraph.nodes[context.projectName ?? '']), Effect.fromNullishOr(context.targetName)]);
                const openInspector = yield* Effect.cached(
                    Effect.gen(function* () {
                        const { HashPlanInspector } = yield* Effect.tryPromise({
                            try: () => import('nx/src/hasher/hash-plan-inspector'),
                            catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx HashPlanInspector'),
                        });
                        const inspector = new HashPlanInspector(projectGraph, root, context.nxJsonConfiguration);
                        yield* Effect.tryPromise({
                            try: () => inspector.init(),
                            catch: (cause) => new Cause.UnknownError(cause, `Failed to initialize HashPlanInspector for ${root}`),
                        });
                        return inspector;
                    }),
                );
                const outputs = Effect.fnUntraced(function* (of: string) {
                    const inspector = yield* openInspector;
                    const id = createTaskId(project.name, of, configurationName);
                    const inspected = inspector.inspectTaskInputs({ project: project.name, target: of, ...(configurationName !== undefined && { configuration: configurationName }) });
                    const [written, dependencies] = [inspected[id]?.depOutputs ?? [], Record.keys(inspected).filter((task) => task !== id)];
                    return written.length > 0 || dependencies.length === 0 ? written.toSorted() : yield* new Cause.NoSuchElementError(`${id} depends on ${dependencies.join(' ')}, which wrote no file its dependentTasksOutputFiles inputs match`);
                });
                return { success: (yield* Pull.catchDone(operate(decoded, { ...context, project, files: outputs(target), outputs }), (reason: string) => Console.log(reason))) !== false };
            }),
        );
    return Object.assign(execute, { options });
};

const batchExecutor = <S extends ExecutorOptions>(options: S, body: (tasks: readonly { readonly id: string; readonly options: S['Type'] & Run; readonly project: ProjectGraphProjectNode }[], context: ExecutorContext) => Stream.Stream<BatchExecutorTaskResult, Error | readonly Error[], NodeServices.NodeServices>) => {
    const decode = decodeOptions(options);
    const execute = (...call: readonly [raw: unknown, context: ExecutorContext] | readonly [graph: TaskGraph, raw: Record.ReadonlyRecord<string, unknown>, overrides: unknown, context: ExecutorContext]) => {
        const alone = call.length === 2;
        const context = alone ? call[1] : call[3];
        const { projectName = '', targetName = '', configurationName, projectGraph } = context;
        const stated = alone ? [[createTaskId(projectName, targetName, configurationName), projectName, call[0]] as const] : Record.values(call[0].tasks).map(({ id, target }) => [id, target.project, call[1][id]] as const);
        return Effect.forEach(stated, ([id, name, raw]) => Effect.map(Effect.all([decode(raw), Effect.fromNullishOr(projectGraph.nodes[name])]), ([decoded, project]) => ({ id, options: decoded, project })))
            .pipe(
                Effect.map((tasks) => body(tasks, context)),
                Stream.unwrap,
                Stream.tap(({ result }) => (alone && String.isNonEmpty(result.terminalOutput) ? Console.log(result.terminalOutput) : Effect.void)),
                Stream.map(({ task, result }) => ({ task, result, success: result.success })),
                Stream.mapError(runtime.normalizeError),
                Stream.provide(runtime.layer),
                Stream.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()),
                Stream.toReadableStream(),
            )
            .values();
    };
    return Object.assign(execute, { options });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const executor = Object.assign(singleExecutor, { batch: batchExecutor });

// --- [EXPORTS] -------------------------------------------------------------------------

export { executor };
