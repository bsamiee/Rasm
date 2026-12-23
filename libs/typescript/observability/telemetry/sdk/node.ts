import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { ATTR_SERVICE_INSTANCE_ID } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID, METRIC_V8JS_GC_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Operation } from '@rasm/metrics/operation';
import { RuntimeMetrics } from '@rasm/metrics/runtime.node';
import { Series } from '@rasm/metrics/series';
import { Array, Cause, Config, ConfigProvider, Duration, Effect, Exit, Formatter, Function, Layer, Logger, LogLevel, Metric, Option, Predicate, Record, References, Result, Runtime, Schedule, Schema, SchemaTransformation, String, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Headers, HttpClient, HttpTraceContext } from 'effect/http';
import type { OtlpResource } from 'effect/observability';
import { UserDirectories } from 'effect/persistence';
import { LogRecord } from '#/logs/record';
import { RotatingFile } from '#/logs/rotating-file.node';
import { SystemLog } from '#/logs/system';
import { OtlpTelemetry } from '#/otlp';

// --- [VALUES] --------------------------------------------------------------------------

const LEVEL_ALIASES: Record.ReadonlyRecord<string, LogLevel.LogLevel> = { notice: 'Info', warning: 'Warn', critical: 'Fatal' };

// --- [TYPES] ---------------------------------------------------------------------------

interface NodeOptions extends Partial<Parameters<typeof LogRecord.layer>[1]> {
    readonly resource: NonNullable<Parameters<typeof OtlpResource.make>[0]> & { readonly serviceName: string };
    readonly file?: { readonly path: string; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined } | undefined;
    readonly metrics?: Layer.Layer<never> | undefined;
    readonly exporters?: Layer.Layer<never> | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const LogTarget = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));
const Level = Token.pipe(Schema.decode(SchemaTransformation.transform({ decode: (level): string => LEVEL_ALIASES[level] ?? String.capitalize(level), encode: String.toLowerCase })), Schema.decodeTo(Schema.Literals(LogLevel.values)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInterrupted = (exit: Exit.Exit<unknown, unknown>) => exit.pipe(Exit.getCause, Option.exists(Cause.hasInterruptsOnly));

const logDirectory = (serviceName: string) => {
    const directories = UserDirectories.make();
    return Effect.orDie(process.platform === 'darwin' ? Effect.map(directories.home, (home) => join(home, 'Library', 'Logs', serviceName)) : directories.state(serviceName));
};

const terminalWarnings = () => {
    const pretty = Logger.consolePrettyTty();
    return Array.liftPredicate(() => process.stderr.isTTY)(
        Logger.make((entry: Logger.Options<unknown>) => {
            Array.liftPredicate(({ logLevel }: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn'))(entry).forEach(pretty.log);
        }),
    );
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtimeMetrics = Layer.mergeAll(
    Metric.enableRuntimeMetricsLayer,
    Series.layer(Schedule.spaced('10 seconds'), RuntimeMetrics.eventLoop(), RuntimeMetrics.heap, RuntimeMetrics.resources(64)),
    RuntimeMetrics.garbageCollection(Operation.duration(METRIC_V8JS_GC_DURATION, { min: '1 milli', max: '10 seconds', precision: 0.35 })),
);

const envContextLayer = Config.all({ traceparent: Config.option(Config.String('TRACEPARENT')), baggage: Config.option(Config.String('BAGGAGE')) }).pipe(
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

const NodeTelemetry = {
    layer(options: NodeOptions): Layer.Layer<never> {
        const { resource, level, filter } = options;
        const file = Option.fromUndefinedOr(options.file);
        const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
        const json = Logger.map(record, Formatter.formatJson);
        const sinks: NonNullable<NodeOptions['sinks']> = options.sinks ?? Option.match(file, { onNone: () => [Logger.withConsoleError(json)], onSome: ({ path, rotation }) => [RotatingFile.toLogger(json, path, rotation).pipe(Effect.provide(layer)), ...terminalWarnings()] });
        const hooks = Effect.gen(function* () {
            const services = yield* Effect.context<never>();
            const report = { compact: true, excludeEnv: true, reportOnFatalError: true, reportOnUncaughtException: true, ...Option.match(file, { onNone: () => ({ filename: 'stderr' }), onSome: ({ path }) => ({ directory: dirname(path), filename: `${parse(path).name}.report.json` }) }) };
            const before = Struct.pick(process.report, Struct.keys(report));
            const reportUncaught = (...[error, origin]: ProcessEventMap['uncaughtExceptionMonitor']) => Cause.die(error).pipe(Effect.logFatal, Effect.annotateLogs({ origin }), Effect.runSyncWith(services)<void, never>);
            yield* Effect.acquireRelease(
                Effect.sync(() => Object.assign(process.report, report)),
                Function.constant(Effect.sync(() => Object.assign(process.report, before))),
            );
            yield* Effect.acquireRelease(
                Effect.sync(() => process.on('uncaughtExceptionMonitor', reportUncaught)),
                Function.constant(Effect.sync(() => process.removeListener('uncaughtExceptionMonitor', reportUncaught))),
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
        }).pipe(Layer.effectDiscard);
        return hooks.pipe(
            Layer.provideMerge(
                Effect.serviceOption(SystemLog).pipe(
                    Effect.flatMap(Option.match({ onNone: () => Effect.succeedNone, onSome: (log) => log.open(resource.serviceName).pipe(Effect.asSome) })),
                    Effect.map(
                        Option.match({
                            onNone: () => Layer.empty,
                            onSome: (writeLine) => {
                                const sink = Logger.make((entry: Logger.Options<unknown>) => {
                                    const formatted = record.log(entry);
                                    writeLine(formatted.scope ?? resource.serviceName, entry.logLevel, () => LogRecord.formatText(formatted));
                                });
                                return Layer.merge(Logger.layer([sink], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace'));
                            },
                        }),
                    ),
                    Effect.catch((error) => Effect.logWarning('system log unavailable', Cause.fail(error)).pipe(Effect.as(Layer.empty))),
                    Layer.unwrap,
                ),
            ),
            Layer.provideMerge(
                UndefinedOr.match(options.exporters, {
                    onDefined: (exporters) => LogRecord.layer(exporters, { sinks, level, filter }),
                    onUndefined: () =>
                        OtlpTelemetry.layerFromConfig({ resource: { ...resource, attributes: { [ATTR_SERVICE_INSTANCE_ID]: SecureRandom.uuidV4Unsafe(), ...resource.attributes } }, sinks, level, filter }).pipe(
                            Layer.provide([
                                Effect.serviceOption(HttpClient.HttpClient).pipe(Effect.map(Option.match({ onNone: () => layerNodeHttp, onSome: Layer.succeed(HttpClient.HttpClient) })), Layer.unwrap),
                                ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_TIMEOUT: `${Duration.toMillis(options.shutdownTimeout ?? 500)}` })),
                            ]),
                        ),
                }),
            ),
            Layer.provideMerge(
                options.metrics ??
                    isExported('METRICS').pipe(
                        Effect.map((exported) => (exported ? runtimeMetrics : Layer.empty)),
                        Layer.unwrap,
                    ),
            ),
            Layer.provideMerge([Layer.succeed(Logger.LogToStderr, true), envContextLayer]),
        );
    },
    layerFromConfig: Effect.fnUntraced(function* (options: Omit<NodeOptions, 'file'> & { readonly target: typeof LogTarget.Type; readonly file?: string | undefined; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined }): Effect.fn.Return<Layer.Layer<never>> {
        const { resource, target, level, filter, file, rotation, ...rest } = options;
        const settings = yield* Effect.all(
            {
                level: Config.schema(Level, 'level').pipe(Config.option, Config.nested('log')),
                filter: Config.Record(Schema.String, Level, 'filter', { trim: true }).pipe(Config.option, Config.nested('log')),
                target: Config.schema(LogTarget, 'target').pipe(Config.option, Config.nested('log')),
                size: Config.schema(RotatingFile.Size, 'size').pipe(Config.option, Config.nested('log')),
                age: Config.schema(RotatingFile.Age, 'age').pipe(Config.option, Config.nested('log')),
                backups: Config.schema(RotatingFile.Backups, 'backups').pipe(Config.option, Config.nested('log')),
            },
            { mode: 'result' },
        );
        const selected = <A>(result: Result.Result<Option.Option<A>, Config.ConfigError>) => result.pipe(Result.getSuccess, Option.flatten, Option.getOrUndefined);
        const destination = yield* {
            exported: Effect.succeed({ sinks: terminalWarnings() }),
            stderr: Effect.succeed({}),
            file: UndefinedOr.match(file, { onDefined: Effect.succeed, onUndefined: () => Effect.map(logDirectory(resource.serviceName), (folder) => join(folder, `${resource.serviceName}.log`)) }).pipe(
                Effect.map((path) => ({ file: { path, rotation: { size: selected(settings.size) ?? rotation?.size, age: selected(settings.age) ?? rotation?.age, backups: selected(settings.backups) ?? rotation?.backups } } })),
            ),
        }[selected(settings.target) ?? (target === 'file' && (yield* isExported('LOGS')) ? 'exported' : target)];
        return Effect.forEach(
            Record.toEntries(Record.filterMap(settings, (result: Result.Result<unknown, Config.ConfigError>) => Result.flip(result))),
            Effect.fnUntraced(function* ([setting, error]) {
                const value = yield* Effect.option(Config.String(setting).pipe(Config.nested('log')));
                yield* Effect.annotateLogs(Effect.logWarning('setting value unrecognized, default kept', Cause.fail(error)), { variable: `log.${setting}`, ...Record.getSomes({ value }) });
            }),
            { discard: true },
        ).pipe(
            Effect.andThen(Effect.addFinalizer((exit) => Effect.logInfo('process interrupted').pipe(Effect.when(Effect.sync(() => isInterrupted(exit)))))),
            Layer.effectDiscard,
            Layer.provideMerge(NodeTelemetry.layer({ ...rest, ...destination, resource, level: level ?? selected(settings.level) ?? References.MinimumLogLevel.defaultValue(), filter: { ...filter, ...selected(settings.filter) } })),
        );
    }, Layer.unwrap),
    logDirectory,
    runtimeMetrics,
    configProvider: (name: string, ...preferences: readonly ConfigProvider.ConfigProvider[]) =>
        Array.reduce([...preferences, ConfigProvider.constantCase(ConfigProvider.fromEnv()), ConfigProvider.fromUnknown(Struct.Record(['HOME', 'USERPROFILE'], homedir()))], ConfigProvider.fromEnv().pipe(ConfigProvider.nested(name), ConfigProvider.constantCase), (chain, next) => ConfigProvider.orElse(chain, next)),
    teardown: ((exit, onExit) => (isInterrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit))) satisfies Runtime.Teardown,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
