import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { ATTR_SERVICE_INSTANCE_ID } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, Context, type Duration, Effect, Exit, FiberDiagnostics, Formatter, Function, Layer, Logger, LogLevel, Match, Option, Predicate, References, Runtime, Schema, SchemaTransformation, Struct, Supervisor, flow } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Headers, type HttpClient, HttpTraceContext } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { UserDirectories } from 'effect/persistence';
import { fiberWaits } from '#/fiber-waits';
import { LogRecord } from '#/logs/record';
import { RotatingFile } from '#/logs/rotating-file.node';
import { SystemLog } from '#/logs/system';
import { runtimeMetrics } from '#/metrics/runtime.node';
import { SystemStatistics } from '#/metrics/system-statistics.node';
import { Telemetry } from '#/telemetry';

// --- [TYPES] ---------------------------------------------------------------------------

type SharedOptions = NonNullable<Parameters<typeof Telemetry.layer>[0]>;
type NodeOptions = Omit<SharedOptions, 'resource' | 'loggers'> & {
    readonly resource: NonNullable<SharedOptions['resource']> & { readonly serviceName: string };
    readonly metrics?: Layer.Layer<never, never, SystemStatistics> | undefined;
    readonly exporters?: Layer.Layer<never> | undefined;
    readonly quietFor?: Duration.Input | undefined;
} & ({ readonly file?: ({ readonly path?: string | undefined; readonly whileExported?: boolean | undefined } & NonNullable<Parameters<typeof RotatingFile.toLogger>[2]>) | undefined; readonly loggers?: undefined } | { readonly loggers?: SharedOptions['loggers']; readonly file?: undefined });

const LogTarget = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()), Schema.decodeTo(Schema.Literals(['file', 'stderr'])));

// --- [OPERATIONS] ----------------------------------------------------------------------

const logDirectory = (serviceName: string) => {
    const directories = UserDirectories.make();
    return Effect.orDie(process.platform === 'darwin' ? Effect.map(directories.home, (home) => join(home, 'Library', 'Logs', serviceName)) : directories.state(serviceName));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const parentContext = Config.all({ traceparent: Config.option(Config.String('TRACEPARENT')), baggage: Config.option(Config.String('BAGGAGE')) }).pipe(
    Effect.map(({ traceparent, baggage }) =>
        Layer.mergeAll(
            Layer.empty,
            ...traceparent.pipe(
                Option.flatMap((header) => HttpTraceContext.fromHeaders(Headers.fromInput({ traceparent: header }))),
                Option.map(Layer.parentSpan),
                Option.toArray,
            ),
            ...baggage.pipe(
                Option.map(HttpTraceContext.baggageFromHeader),
                Option.filter(({ size }) => size > 0),
                Option.map(Layer.succeed(HttpTraceContext.CurrentBaggage)),
                Option.toArray,
            ),
        ),
    ),
    Effect.orDie,
    Layer.unwrap,
);

const openSystemLog = (serviceName: string, record: ReturnType<typeof LogRecord.make>) =>
    SystemLog.pipe(
        Effect.flatMap(({ open }) => open(serviceName)),
        Effect.map((writeLine) => {
            const logger = Logger.make((entry: Logger.Options<unknown>) => {
                const formatted = record.log(entry);
                writeLine(formatted.scope ?? serviceName, entry.logLevel, () => LogRecord.formatText(formatted));
            });
            return Layer.merge(Logger.layer([logger], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace'));
        }),
        Effect.catch((error) => Effect.logWarning('system log unavailable', Cause.fail(error)).pipe(Effect.as(Layer.empty))),
        Layer.unwrap,
    );

const watchFibers = Effect.fnUntraced(function* (quietFor: Duration.Input) {
    const diagnostics = yield* FiberDiagnostics.make();
    const report = (state: FiberDiagnostics.FiberState) => {
        const { fiber, parent } = state;
        const waits = state._tag === 'Blocked' ? fiberWaits(state.blockedOn, (id) => `fiber #${id}`).join(', ') : '';
        Effect.logWarning('fiber stands still').pipe(Effect.annotateLogs({ 'fiber.id': fiber.id, 'fiber.waits_on': waits || state._tag.toLowerCase(), ...(parent && { 'fiber.parent_id': parent.id }) }), Effect.runSyncWith(Context.add(fiber.context, Supervisor.Supervisor, undefined))<void, never>);
    };
    yield* Effect.addFinalizer((exit) =>
        FiberDiagnostics.settle(diagnostics).pipe(
            Effect.andThen(FiberDiagnostics.unjoinedDefects(diagnostics, { except: Option.getOrUndefined(Exit.getCause(exit)) })),
            Effect.flatMap(Effect.forEach(({ fiberId, cause }) => Effect.logError('defect of a fiber nobody joined', cause).pipe(Effect.annotateLogs({ 'fiber.id': fiberId })), { discard: true })),
        ),
    );
    yield* FiberDiagnostics.watch(diagnostics, { quietFor, onStall: (states) => states.forEach(report) });
    return Supervisor.layer(diagnostics);
}, Layer.unwrap);

const reportEnd = Effect.fnUntraced(function* (path: Option.Option<string>, invalidSettings: SharedOptions['invalidSettings']) {
    const [services, { flush }] = yield* Effect.all([Effect.context<never>(), OtlpExporter.Flusher]);
    const report = { compact: true, excludeEnv: true, reportOnFatalError: true, reportOnUncaughtException: true, ...Option.match(path, { onNone: () => ({ filename: 'stderr' }), onSome: (logPath) => ({ directory: dirname(logPath), filename: `${parse(logPath).name}.report.json` }) }) };
    const previousReport = Struct.pick(process.report, Struct.keys(report));
    const logUncaught = (...[error, origin]: ProcessEventMap['uncaughtExceptionMonitor']) => Cause.die(error).pipe(Effect.logFatal, Effect.annotateLogs({ origin }), Effect.runSyncWith(services)<void, never>);
    const detach = () => {
        process.removeListener('uncaughtExceptionMonitor', logUncaught).removeListener('uncaughtException', endAfterExport);
    };
    const endAfterExport = (error: Error) => {
        Array.liftPredicate(() => process.listenerCount('uncaughtException') === 1)(error).forEach((uncaught) => {
            Effect.runCallbackWith(services)(flush.pipe(Effect.andThen(Effect.sync(detach)), Effect.andThen(Effect.yieldNow)), {
                onExit: () => {
                    throw uncaught;
                },
            });
        });
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            Object.assign(process.report, report);
            process.on('uncaughtExceptionMonitor', logUncaught).on('uncaughtException', endAfterExport);
        }),
        () =>
            Effect.sync(() => {
                detach();
                Object.assign(process.report, previousReport);
            }),
    );
    yield* Effect.addFinalizer((exit) =>
        exit.pipe(
            Exit.getCause,
            Option.filter(Predicate.not(Cause.hasInterruptsOnly)),
            Option.flatMap((cause) => {
                const error = Cause.squash(cause);
                return Predicate.isObject(error) && Runtime.getErrorReported(error) ? Option.some(cause.pipe(Effect.logError, Effect.andThen(Effect.sync(() => Reflect.set(error, Runtime.errorReported, false))))) : Option.none();
            }),
            Effect.transposeOption,
        ),
    );
    yield* Effect.addFinalizer((exit) => (exit.pipe(Exit.getCause, Option.exists(Cause.hasInterruptsOnly)) ? Effect.logInfo('process interrupted') : Effect.void));
    yield* LogRecord.warnInvalidSettings(invalidSettings);
});

const start = Effect.fnUntraced(function* <R>(options: NodeOptions, systemLog: (serviceName: string, record: ReturnType<typeof LogRecord.make>) => Layer.Layer<never, never, R>): Effect.fn.Return<Layer.Layer<OtlpExporter.Flusher, never, HttpClient.HttpClient | SystemStatistics | R>> {
    const { resource, file, exporters, metrics, quietFor, invalidSettings, shutdownTimeout = '500 millis', ...shared } = options;
    const { serviceName } = resource;
    const { path: configuredPath, whileExported = false, ...rotation } = file ?? {};
    const isWritten = file !== undefined && (whileExported || !(yield* Telemetry.isExported('LOGS', options)));
    const path = isWritten ? Option.some(configuredPath ?? join(yield* logDirectory(serviceName), `${serviceName}.log`)) : Option.none();
    const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
    const json = Logger.map(record, Formatter.formatJson);
    const pretty = Logger.consolePrettyTty();
    const terminal = process.stderr.isTTY ? [Logger.make((entry: Logger.Options<unknown>) => (LogLevel.isGreaterThanOrEqualTo(entry.logLevel, 'Warn') ? pretty.log(entry) : undefined))] : [];
    const loggers = options.loggers ?? (file === undefined ? [Logger.withConsoleError(json)] : [...Option.toArray(path).map((logPath) => RotatingFile.toLogger(json, logPath, rotation)), ...terminal]);
    return Layer.effectDiscard(reportEnd(path, invalidSettings)).pipe(
        Layer.provideMerge(quietFor === undefined ? Layer.empty : watchFibers(quietFor)),
        Layer.provideMerge(systemLog(serviceName, record)),
        Layer.provideMerge(
            exporters === undefined ? Telemetry.layer({ metricsTemporality: 'cumulative', ...shared, resource: { ...resource, attributes: { [ATTR_SERVICE_INSTANCE_ID]: SecureRandom.uuidV4Unsafe(), ...resource.attributes } }, shutdownTimeout, loggers }) : LogRecord.layer(exporters, { ...shared, loggers }),
        ),
        Layer.provideMerge(metrics ?? ((yield* Telemetry.isExported('METRICS', options)) ? runtimeMetrics() : Layer.empty)),
        Layer.provideMerge([Layer.succeed(Logger.LogToStderr, true), parentContext, Telemetry.layerFlusher(options.flushTimeout ?? shutdownTimeout)]),
    );
}, Layer.unwrap);

const layerNoDeps = (options: NodeOptions): Layer.Layer<OtlpExporter.Flusher, never, HttpClient.HttpClient> =>
    Layer.provide(
        start(options, () => Layer.empty),
        SystemStatistics.layer,
    );

const layerWithHttp = flow(layerNoDeps, Layer.provide(layerNodeHttp));

const NodeTelemetry = {
    layer: layerWithHttp,
    layerConfig: (options: Config.Config<NodeOptions>) => options.pipe(Effect.map(layerWithHttp), Layer.unwrap),
    layerNoDeps,
    layerSystem: (options: NodeOptions) => Layer.provide(start(options, openSystemLog), layerNodeHttp),
    environment: ({ file, loggers, ...options }: NodeOptions): Config.Config<NodeOptions> =>
        Config.all({
            shared: Telemetry.environment(options),
            target: LogRecord.setting('target', (name) => Config.schema(LogTarget, name)),
            size: LogRecord.setting('size', (name) => Config.schema(RotatingFile.Size, name)),
            age: LogRecord.setting('age', (name) => Config.schema(RotatingFile.Age, name)),
            backups: LogRecord.setting('backups', (name) => Config.schema(RotatingFile.Backups, name)),
        }).pipe(
            Config.map(({ shared, target, size, age, backups }) => {
                const rotatedFile = { ...file, size: size.value ?? file?.size, age: age.value ?? file?.age, backups: backups.value ?? file?.backups };
                return {
                    ...shared,
                    ...Match.value(target.value).pipe(
                        Match.when('file', () => ({ file: { ...rotatedFile, whileExported: true } })),
                        Match.when('stderr', Function.constant({})),
                        Match.orElse(() => (file === undefined ? { loggers } : { file: rotatedFile })),
                    ),
                    invalidSettings: [shared, target, size, age, backups].flatMap(Struct.get('invalidSettings')),
                };
            }),
        ),
    logDirectory,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
