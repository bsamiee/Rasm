import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { ATTR_SERVICE_INSTANCE_ID } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, ConfigProvider, Duration, Effect, Exit, Formatter, Function, Layer, Logger, LogLevel, Match, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaTransformation, String, Struct, flow } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Headers, type HttpClient, HttpTraceContext } from 'effect/http';
import { OtlpExporter, type OtlpResource } from 'effect/observability';
import { UserDirectories } from 'effect/persistence';
import { LogRecord } from '#/logs/record';
import { RotatingFile } from '#/logs/rotating-file';
import { SystemLog } from '#/logs/system';
import { runtimeMetrics } from '#/metrics/runtime.node';
import { SystemStatistics } from '#/metrics/system-statistics.node';
import { Telemetry } from '#/telemetry';

// --- [VALUES] --------------------------------------------------------------------------

const LEVEL_ALIASES: Record.ReadonlyRecord<string, LogLevel.LogLevel> = { notice: 'Info', warning: 'Warn', critical: 'Fatal' };

// --- [TYPES] ---------------------------------------------------------------------------

type NodeOptions = {
    readonly resource: NonNullable<Parameters<typeof OtlpResource.make>[0]> & { readonly serviceName: string };
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly metrics?: Layer.Layer<never, never, SystemStatistics> | undefined;
    readonly exporters?: Layer.Layer<never> | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
    readonly refused?: readonly { readonly variable: string; readonly value: Option.Option<string>; readonly error: Config.ConfigError }[] | undefined;
} & (
    | { readonly file?: ({ readonly path?: string | undefined; readonly whileExported?: boolean | undefined } & NonNullable<Parameters<typeof RotatingFile.toLogger>[2]>) | undefined; readonly loggers?: undefined }
    | { readonly loggers?: Parameters<typeof LogRecord.layer>[1]['loggers'] | undefined; readonly file?: undefined }
);

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const LogTarget = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));
const Level = Token.pipe(Schema.decode(SchemaTransformation.transform({ decode: (level): string => LEVEL_ALIASES[level] ?? String.capitalize(level), encode: String.toLowerCase })), Schema.decodeTo(Schema.Literals(LogLevel.values)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInterrupted = (exit: Exit.Exit<unknown, unknown>) => exit.pipe(Exit.getCause, Option.exists(Cause.hasInterruptsOnly));

const logDirectory = (serviceName: string) => {
    const directories = UserDirectories.make();
    return Effect.orDie(process.platform === 'darwin' ? Effect.map(directories.home, (home) => join(home, 'Library', 'Logs', serviceName)) : directories.state(serviceName));
};

const isExported = (signal: 'LOGS' | 'METRICS') =>
    Config.all({
        disabled: Config.withDefault(Config.Boolean('OTEL_SDK_DISABLED'), false),
        endpoint: Config.String(`OTEL_EXPORTER_OTLP_${signal}_ENDPOINT`).pipe(
            Config.orElse(() => Config.String('OTEL_EXPORTER_OTLP_ENDPOINT')),
            Config.option,
        ),
        exporters: Config.withDefault(Config.Array(Schema.String, `OTEL_${signal}_EXPORTER`), ['otlp']),
    }).pipe(
        Effect.map(({ disabled, endpoint, exporters }) => !disabled && Option.exists(endpoint, String.isNonEmpty) && exporters.includes('otlp')),
        Effect.orElseSucceed(Function.constFalse),
    );

const setting = <A>(name: string, config: (name: string) => Config.Config<A>): Config.Config<Result.Result<A | undefined, NonNullable<NodeOptions['refused']>[number]>> =>
    config(name).pipe(
        Config.option,
        Config.map(flow(Option.getOrUndefined, Result.succeed)),
        Config.orElse((error) =>
            Config.String(name).pipe(
                Config.option,
                Config.map((value) => Result.fail({ variable: `log.${name}`, value, error })),
            ),
        ),
    );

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

const start = Effect.fnUntraced(function* <R>(
    { resource, level, filter, file, loggers, exporters, metrics, refused = [], shutdownTimeout = 500 }: NodeOptions,
    systemLog: (serviceName: string, record: ReturnType<typeof LogRecord.make>) => Layer.Layer<never, never, R>,
): Effect.fn.Return<Layer.Layer<OtlpExporter.Flusher, never, HttpClient.HttpClient | SystemStatistics | R>> {
    const { serviceName } = resource;
    const { path: stated, whileExported = false, ...rotation } = file ?? {};
    const isWritten = file !== undefined && (whileExported || !(yield* isExported('LOGS')));
    const path = isWritten ? Option.some(stated ?? join(yield* logDirectory(serviceName), `${serviceName}.log`)) : Option.none();
    const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
    const json = Logger.map(record, Formatter.formatJson);
    const pretty = Logger.consolePrettyTty();
    const terminal = process.stderr.isTTY
        ? [
              Logger.make((entry: Logger.Options<unknown>) => {
                  Array.liftPredicate(({ logLevel }: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn'))(entry).forEach(pretty.log);
              }),
          ]
        : [];
    const logs = { level, filter, loggers: loggers ?? (file === undefined ? [Logger.withConsoleError(json)] : [...Option.toArray(path).map((at) => RotatingFile.toLogger(json, at, rotation).pipe(Effect.provide(layer))), ...terminal]) };
    const crashReports = Effect.gen(function* () {
        const services = yield* Effect.context<never>();
        const report = { compact: true, excludeEnv: true, reportOnFatalError: true, reportOnUncaughtException: true, ...Option.match(path, { onNone: () => ({ filename: 'stderr' }), onSome: (at) => ({ directory: dirname(at), filename: `${parse(at).name}.report.json` }) }) };
        const before = Struct.pick(process.report, Struct.keys(report));
        const reportUncaught = (...[error, origin]: ProcessEventMap['uncaughtExceptionMonitor']) => Cause.die(error).pipe(Effect.logFatal, Effect.annotateLogs({ origin }), Effect.runSyncWith(services)<void, never>);
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                Object.assign(process.report, report);
                process.on('uncaughtExceptionMonitor', reportUncaught);
            }),
            () =>
                Effect.sync(() => {
                    process.removeListener('uncaughtExceptionMonitor', reportUncaught);
                    Object.assign(process.report, before);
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
        yield* Effect.addFinalizer((exit) => (isInterrupted(exit) ? Effect.logInfo('process interrupted') : Effect.void));
        yield* Effect.forEach(refused, ({ variable, value, error }) => Effect.annotateLogs(Effect.logWarning('setting value unrecognized, default kept', Cause.fail(error)), { variable, ...Record.getSomes({ value }) }), { discard: true });
    });
    return Layer.effectDiscard(crashReports).pipe(
        Layer.provideMerge(systemLog(serviceName, record)),
        Layer.provideMerge(
            exporters === undefined
                ? Telemetry.layer({ resource: { ...resource, attributes: { [ATTR_SERVICE_INSTANCE_ID]: SecureRandom.uuidV4Unsafe(), ...resource.attributes } }, ...logs }).pipe(Layer.provide(ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_TIMEOUT: `${Duration.toMillis(shutdownTimeout)}` }))))
                : LogRecord.layer(exporters, logs),
        ),
        Layer.provideMerge(
            metrics ??
                isExported('METRICS').pipe(
                    Effect.map((exported) => (exported ? runtimeMetrics() : Layer.empty)),
                    Layer.unwrap,
                ),
        ),
        Layer.provideMerge([Layer.succeed(Logger.LogToStderr, true), parentContext, OtlpExporter.layerFlusher]),
    );
}, Layer.unwrap);

const layerNoDeps = (options: NodeOptions): Layer.Layer<OtlpExporter.Flusher, never, HttpClient.HttpClient> =>
    Layer.provide(
        start(options, () => Layer.empty),
        SystemStatistics.layer,
    );

const provided = flow(layerNoDeps, Layer.provide(layerNodeHttp));

const NodeTelemetry = {
    layer: provided,
    layerConfig: (options: Config.Config<NodeOptions>) => options.pipe(Effect.map(provided), Layer.unwrap),
    layerNoDeps,
    layerSystem: (options: NodeOptions) => Layer.provide(start(options, openSystemLog), layerNodeHttp),
    environment: ({ file, loggers, ...options }: NodeOptions): Config.Config<NodeOptions> =>
        Config.all({
            level: setting('level', (name) => Config.schema(Level, name)),
            filter: setting('filter', (name) => Config.Record(Schema.String, Level, name, { trim: true })),
            target: setting('target', (name) => Config.schema(LogTarget, name)),
            size: setting('size', (name) => Config.schema(RotatingFile.Size, name)),
            age: setting('age', (name) => Config.schema(RotatingFile.Age, name)),
            backups: setting('backups', (name) => Config.schema(RotatingFile.Backups, name)),
        }).pipe(
            Config.nested('log'),
            Config.map(({ level, filter, target, size, age, backups }) => {
                const written = { ...file, size: Result.getOrUndefined(size) ?? file?.size, age: Result.getOrUndefined(age) ?? file?.age, backups: Result.getOrUndefined(backups) ?? file?.backups };
                return {
                    ...options,
                    level: Result.getOrUndefined(level) ?? options.level,
                    filter: { ...options.filter, ...Result.getOrUndefined(filter) },
                    ...target.pipe(
                        Result.getOrUndefined,
                        Match.value,
                        Match.when('file', () => ({ file: { ...written, whileExported: true } })),
                        Match.when('stderr', () => ({})),
                        Match.orElse(() => (file === undefined ? { loggers } : { file: written })),
                    ),
                    refused: Array.getFailures([level, filter, target, size, age, backups]),
                };
            }),
        ),
    logDirectory,
    configProvider: (name: string, ...preferences: readonly ConfigProvider.ConfigProvider[]) =>
        Array.reduce([...preferences, ConfigProvider.constantCase(ConfigProvider.fromEnv()), ConfigProvider.fromUnknown(Struct.Record(['HOME', 'USERPROFILE'], homedir()))], ConfigProvider.fromEnv().pipe(ConfigProvider.nested(name), ConfigProvider.constantCase), (chain, next) => ConfigProvider.orElse(chain, next)),
    teardown: ((exit, onExit) => (isInterrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit))) satisfies Runtime.Teardown,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
