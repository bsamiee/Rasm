import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { OtelLogger, OtelTracer, Resource } from '@effect/opentelemetry';
import { layer } from '@effect/platform-node/NodeServices';
import { type DiagLogger, DiagLogLevel, diag, ROOT_CONTEXT, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, getBooleanFromEnv, getStringFromEnv, getStringListFromEnv, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { ConfigurationModel } from '@opentelemetry/sdk-config';
import type { StartSdkFromEnvOptions } from '@opentelemetry/sdk-node';
import { ATTR_PROCESS_PID, METRIC_V8JS_GC_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Operation } from '@rasm/metrics/operation';
import { RuntimeMetrics } from '@rasm/metrics/runtime.node';
import { Series } from '@rasm/metrics/series';
import { Array, Cause, Config, ConfigProvider, Context, Duration, Effect, Exit, Formatter, Function, Iterable, Layer, Logger, LogLevel, Metric, MutableHashMap, MutableRef, Option, Predicate, Record, References, Result, Runtime, Schedule, Schema, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpClient, HttpTraceContext } from 'effect/http';
import { OtlpMetrics } from 'effect/observability';
import { UserDirectories } from 'effect/persistence';
import { LogRecord } from '#/logs/record';
import { RotatingFile } from '#/logs/rotating-file.node';
import { SystemLog } from '#/logs/system';
import { OtlpTelemetry } from '#/otlp';
import { OtelRuntime } from '#/sdk/otel-runtime';

// --- [TYPES] ---------------------------------------------------------------------------

interface NodeOptions extends Partial<Parameters<typeof LogRecord.layer>[1]> {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly file?: { readonly path: string; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined } | undefined;
    readonly metrics?: false | { readonly collect?: Layer.Layer<never> | undefined; readonly export?: false | ReturnType<typeof OtlpMetrics.layer> | undefined } | undefined;
    readonly sdk?: Omit<StartSdkFromEnvOptions, 'metricReaders' | 'views'> | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIAG_LEVELS: Record<keyof DiagLogger, LogLevel.Severity> = { error: 'Error', warn: 'Warn', info: 'Info', debug: 'Debug', verbose: 'Trace' };
const CONFIG_DIAG_LEVELS: Record.ReadonlyRecord<string, DiagLogLevel> = { trace: DiagLogLevel.ALL, trace2: DiagLogLevel.VERBOSE, trace3: DiagLogLevel.VERBOSE, trace4: DiagLogLevel.VERBOSE, fatal: DiagLogLevel.NONE, fatal2: DiagLogLevel.NONE, fatal3: DiagLogLevel.NONE, fatal4: DiagLogLevel.NONE };

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const LogTarget = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));
const Level = Token.pipe(Schema.decodeTo(Schema.Literals(['all', 'trace', 'debug', 'info', 'notice', 'warn', 'warning', 'error', 'fatal', 'critical', 'none']).transform(['All', 'Trace', 'Debug', 'Info', 'Info', 'Warn', 'Warn', 'Error', 'Fatal', 'Fatal', 'None'])));
const decodeAttribute = Schema.decodeResult(Schema.Union([Schema.String, Schema.Finite, Schema.Boolean, Schema.String.pipe(Schema.Array, Schema.mutable), Schema.Finite.pipe(Schema.Array, Schema.mutable), Schema.Boolean.pipe(Schema.Array, Schema.mutable)]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const importModule = <A>(load: () => Promise<A>, subject: string) => Effect.tryPromise({ try: load, catch: (cause) => new Cause.UnknownError(cause, `${subject} unavailable`) });
const warnFailure = (error: Cause.UnknownError) => Effect.logWarning(error.message, Cause.fail(error));
const isInterrupted = (exit: Exit.Exit<unknown, unknown>) => Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause);
const diagLevelFromEnv = (override?: string) => diagLogLevelFromString((override ?? getStringFromEnv('OTEL_LOG_LEVEL'))?.trim()) ?? DiagLogLevel.WARN;

const logDirectory = (serviceName: string) => {
    const directories = UserDirectories.make();
    return Effect.orDie(process.platform === 'darwin' ? Effect.map(directories.home, (home) => join(home, 'Library', 'Logs', serviceName)) : directories.state(serviceName));
};

const startSdk = (launch: { readonly start: () => { readonly shutdown: () => Promise<void> }; readonly signals: Parameters<typeof OtelRuntime.claim>[0]; readonly diagLevel: () => DiagLogLevel; readonly shutdownTimeout: Duration.Input }) =>
    Effect.acquireRelease(
        Effect.gen(function* () {
            const run = Effect.runSyncWith(Context.add(yield* Effect.context<never>(), References.MinimumLogLevel, 'Trace'));
            const seen = MutableHashMap.empty<readonly [LogLevel.Severity, string], true>();
            const diagnostics: DiagLogger = Record.map(DIAG_LEVELS, (severity) => (message: string, ...args: unknown[]) => {
                const key = [severity, Formatter.format(message)] as const;
                const size = MutableHashMap.size(seen);
                const fresh = seen.pipe(MutableHashMap.set(key, true), MutableHashMap.size) > size;
                seen.pipe(
                    Iterable.take(Math.max(0, MutableHashMap.size(seen) - 256)),
                    Iterable.forEach(([oldest]) => {
                        MutableHashMap.remove(seen, oldest);
                    }),
                );
                run(fresh ? Effect.logWithLevel(severity)(message, ...args) : Effect.void);
            });
            const priorDiag = OtelRuntime.readGlobal('diag');
            const { sdk, owned, release } = OtelRuntime.claim({ ...launch.signals, ...Struct.pick(OtelRuntime.slots, ['propagation', 'context']) }, launch.start);
            const installedDiag = OtelRuntime.readGlobal('diag');
            const stop = (activeDiag: unknown) =>
                OtelRuntime.shutdown(sdk, launch.shutdownTimeout, 'OpenTelemetry SDK').pipe(
                    Effect.ensuring(Effect.sync(release)),
                    Effect.ensuring(Effect.sync(() => UndefinedOr.match(priorDiag, { onUndefined: () => diag.disable(), onDefined: (logger) => OtelRuntime.writeGlobal('diag', logger) })).pipe(Effect.when(Effect.sync(() => activeDiag !== undefined && OtelRuntime.readGlobal('diag') === activeDiag)))),
                );
            return yield* Option.match(
                Option.liftPredicate(
                    Record.keys(owned),
                    Array.some((key) => key in launch.signals),
                ),
                {
                    onNone: () => stop(installedDiag === priorDiag ? undefined : installedDiag).pipe(Effect.andThen(new Cause.UnknownError(undefined, 'OpenTelemetry SDK registered no provider, SDK disabled'))),
                    onSome: () =>
                        Effect.sync(() => {
                            diag.setLogger(diagnostics, { logLevel: launch.diagLevel(), suppressOverrideMessage: true });
                            return stop(OtelRuntime.readGlobal('diag'));
                        }),
                },
            );
        }),
        Function.identity,
    ).pipe(Effect.asVoid);

const activeSignalsLayer = Effect.fnUntraced(function* (instrumentations: StartSdkFromEnvOptions['instrumentations']) {
    const [traceSdk, logsSdk] = yield* Effect.all([importModule(() => import('@opentelemetry/sdk-trace'), '@opentelemetry/sdk-trace').pipe(Effect.tapError(warnFailure), Effect.option), importModule(() => import('@opentelemetry/sdk-logs'), '@opentelemetry/sdk-logs').pipe(Effect.tapError(warnFailure), Effect.option)], {
        concurrency: 'unbounded',
    });
    yield* Option.liftPredicate(instrumentations?.flat() ?? [], Array.isReadonlyArrayNonEmpty).pipe(
        Option.map(
            Effect.fnUntraced(function* (flat) {
                const { registerInstrumentations } = yield* importModule(() => import('@opentelemetry/instrumentation'), 'OpenTelemetry instrumentation registration');
                yield* Effect.acquireRelease(
                    Effect.sync(() => registerInstrumentations({ instrumentations: flat })),
                    (unregister) => Effect.sync(unregister),
                );
            }, Effect.catch(warnFailure)),
        ),
        Effect.transposeOption,
    );
    return Layer.mergeAll(
        Layer.empty,
        ...Array.liftPredicate(() => Option.exists(traceSdk, ({ TracerProvider }) => OtelRuntime.slots.trace.read() instanceof TracerProvider))(OtelTracer.layerGlobal),
        ...Option.flatMap(logsSdk, ({ LoggerProvider }) => Option.liftPredicate(OtelRuntime.slots.logs.read(), (provider) => provider instanceof LoggerProvider)).pipe(
            Option.map((provider) => Layer.provide(OtelLogger.layer({}), Layer.succeed(OtelLogger.OtelLoggerProvider, provider))),
            Option.toArray,
        ),
    );
});

const signalEnabled = (key: string) => {
    const names = getStringListFromEnv(key) ?? [];
    return names.length > 0 && !names.includes('none') && !getBooleanFromEnv('OTEL_SDK_DISABLED');
};

const runtimeMetrics = Layer.mergeAll(
    Metric.enableRuntimeMetricsLayer,
    Series.layer(Schedule.spaced('10 seconds'), RuntimeMetrics.eventLoop(), RuntimeMetrics.heap, RuntimeMetrics.resources(64)),
    RuntimeMetrics.garbageCollection(Operation.duration(METRIC_V8JS_GC_DURATION, { min: '1 milli', max: '10 seconds', precision: 0.35 })),
);

const nodeMetricsLayer = ({ resource, metrics }: NodeOptions): Layer.Layer<never> =>
    metrics === false
        ? Layer.empty
        : Layer.unwrap(
              Effect.gen(function* () {
                  const collect = metrics?.collect ?? (metrics !== undefined || signalEnabled('OTEL_METRICS_EXPORTER') ? runtimeMetrics : Layer.empty);
                  const http = Option.match(yield* Effect.serviceOption(HttpClient.HttpClient), { onNone: () => FetchHttpClient.layer, onSome: (client) => Layer.succeed(HttpClient.HttpClient, client) });
                  const exporter = metrics?.export ?? OtlpMetrics.layerFromConfig({ resource });
                  return exporter === false ? collect : exporter.pipe(Layer.provide([http, OtlpTelemetry.serialization]), Layer.provideMerge(collect));
              }),
          );

// --- [COMPOSITION] ---------------------------------------------------------------------

const envContextLayer = Layer.unwrap(
    Effect.sync(() => {
        const getter = new EnvironmentGetter();
        return Layer.mergeAll(
            Layer.empty,
            ...Array.fromNullishOr(trace.getSpanContext(new W3CTraceContextPropagator().extract(ROOT_CONTEXT, undefined, getter))).map((span) => Layer.parentSpan(OtelTracer.makeExternalSpan(span))),
            ...Array.fromNullishOr(getter.get(undefined, 'baggage'))
                .map(HttpTraceContext.baggageFromHeader)
                .filter((baggage) => baggage.size > 0)
                .map((baggage) => Layer.succeed(HttpTraceContext.CurrentBaggage, baggage)),
        );
    }),
);

const NodeTelemetry = {
    layer(options: NodeOptions): Layer.Layer<never> {
        const { resource } = options;
        const shutdownTimeout = options.shutdownTimeout ?? Duration.seconds(3);
        const file = Option.fromUndefinedOr(options.file);
        const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
        const json = Logger.map(record, Formatter.formatJson);
        const pretty = Logger.consolePrettyTty();
        const sinks: NonNullable<NodeOptions['sinks']> =
            options.sinks ??
            Option.match(file, {
                onNone: () => [Logger.withConsoleError(json)],
                onSome: ({ path, rotation }) => [
                    RotatingFile.toLogger(json, path, rotation).pipe(Effect.provide(layer)),
                    ...Array.liftPredicate(() => process.stderr.isTTY)(
                        Logger.make((entry: Logger.Options<unknown>) => {
                            Array.liftPredicate(({ logLevel }: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn'))(entry).forEach(pretty.log);
                        }),
                    ),
                ],
            });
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
        }).pipe(
            Effect.andThen(
                Effect.addFinalizer((exit) =>
                    Exit.getCause(exit).pipe(
                        Option.filter(Predicate.not(Cause.hasInterruptsOnly)),
                        Option.bindTo('cause'),
                        Option.bind('error', ({ cause }) =>
                            cause.pipe(
                                Cause.squash,
                                Option.liftPredicate((error): error is object => Predicate.isObject(error) && Runtime.getErrorReported(error)),
                            ),
                        ),
                        Option.map(({ cause, error }) => Effect.logError(cause).pipe(Effect.andThen(Effect.sync(() => Reflect.set(error, Runtime.errorReported, false))))),
                        Effect.transposeOption,
                    ),
                ),
            ),
            Layer.effectDiscard,
        );
        return hooks.pipe(
            Layer.provideMerge(
                Effect.serviceOption(SystemLog).pipe(
                    Effect.map(Option.map((log) => log.open(resource.serviceName))),
                    Effect.flatMap(Effect.transposeOption),
                    Effect.map(
                        Option.map((writeLine) =>
                            Logger.make((entry: Logger.Options<unknown>) => {
                                const formatted = record.log(entry);
                                writeLine(formatted.scope ?? resource.serviceName, entry.logLevel, () => LogRecord.formatText(formatted));
                            }),
                        ),
                    ),
                    Effect.map((logger) => Layer.mergeAll(Layer.empty, ...Option.toArray(logger).map((current) => Layer.merge(Logger.layer([current], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace'))))),
                    Effect.catch((error) => Effect.logWarning('system log unavailable', Cause.fail(error)).pipe(Effect.as(Layer.empty))),
                    Layer.unwrap,
                ),
            ),
            Layer.provideMerge(
                LogRecord.layer(
                    UndefinedOr.match(getStringFromEnv('OTEL_CONFIG_FILE'), {
                        onUndefined: Effect.fnUntraced(function* () {
                            const { instrumentations, ...overrides } = options.sdk ?? {};
                            const active = { spanProcessors: Boolean(overrides.spanProcessors?.length ?? signalEnabled('OTEL_TRACES_EXPORTER')), logRecordProcessors: Boolean(overrides.logRecordProcessors?.length ?? signalEnabled('OTEL_LOGS_EXPORTER')) };
                            const launch = Effect.gen(function* () {
                                const { startNodeSdk } = yield* importModule(() => import('@opentelemetry/sdk-node'), 'OpenTelemetry Node SDK');
                                const diagLevel = diagLevelFromEnv(overrides.logLevel);
                                yield* startSdk({
                                    start: () =>
                                        startNodeSdk({
                                            ...overrides,
                                            ...Record.map(
                                                Record.filter(active, (on) => !on),
                                                () => [],
                                            ),
                                            metricReaders: [],
                                            logLevel: DiagLogLevel[Math.min(diagLevel, DiagLogLevel.WARN)] ?? 'WARN',
                                            resourceAttributes: { ...Resource.configToAttributes(options.resource), ...overrides.resourceAttributes },
                                        }),
                                    signals: Struct.pick(OtelRuntime.slots, ['trace', 'logs']),
                                    diagLevel: Function.constant(diagLevel),
                                    shutdownTimeout,
                                });
                                return yield* activeSignalsLayer(instrumentations);
                            });
                            const traceLogLayer = yield* Record.some(active, Function.identity) ? launch : Effect.succeed(Layer.empty);
                            return Layer.merge(traceLogLayer, nodeMetricsLayer(options));
                        }),
                        onDefined: Effect.fnUntraced(function* (configFile: string) {
                            const [{ startNodeSdk }, { config }, { mergeResourceAttributesConfig }] = yield* importModule(() => Promise.all([import('@opentelemetry/sdk-node'), import('@opentelemetry/api-config'), import('@opentelemetry/sdk-config')]), 'OpenTelemetry SDK packages for config file');
                            const inspected = MutableRef.make(Option.none<ConfigurationModel>());
                            const started = yield* Effect.exit(
                                startSdk({
                                    start: () =>
                                        startNodeSdk({
                                            customizeConfig: (model) => {
                                                MutableRef.set(inspected, Option.some(model));
                                                const existing = new Set((mergeResourceAttributesConfig(model.resource?.attributes ?? undefined, model.resource?.attributes_list) ?? []).filter(({ value }) => value !== null).map(Struct.get('name')));
                                                const additions = Record.collect(
                                                    Record.filterMap(Resource.configToAttributes(options.resource), (raw, name) => (existing.has(name) ? Result.failVoid : Result.mapError(decodeAttribute(globalThis.Array.isArray(raw) ? raw.filter(Predicate.isNotNullish) : raw), Function.constVoid))),
                                                    (name, value) => ({ name, value }),
                                                );
                                                Object.assign(model, { meter_provider: undefined, resource: { ...model.resource, attributes: [...(model.resource?.attributes ?? []), ...additions] } });
                                            },
                                        }),
                                    signals: { ...Struct.pick(OtelRuntime.slots, ['trace', 'logs']), config: { read: () => config.getConfigProvider(), disable: () => config.disable() } },
                                    diagLevel: () =>
                                        inspected.pipe(
                                            MutableRef.get,
                                            Option.flatMapNullishOr(Struct.get('log_level')),
                                            Option.flatMap((level) => Option.firstSomeOf([Record.get(CONFIG_DIAG_LEVELS, level), Option.fromUndefinedOr(diagLogLevelFromString(level.replace(/[2-4]$/v, '')))])),
                                            Option.getOrElse(diagLevelFromEnv),
                                        ),
                                    shutdownTimeout,
                                }),
                            );
                            const model = yield* Effect.fromOption(MutableRef.get(inspected), () => new Cause.UnknownError(configFile, 'OpenTelemetry config file failed to load, SDK disabled'));
                            const traceLogLayer = yield* model.disabled !== true && Exit.isSuccess(started) ? activeSignalsLayer(options.sdk?.instrumentations) : Effect.succeed(Layer.empty);
                            return model.disabled === true ? Layer.empty : Layer.merge(traceLogLayer, nodeMetricsLayer(options));
                        }),
                    }).pipe(
                        Effect.catch((error) => warnFailure(error).pipe(Effect.as(Layer.empty))),
                        Layer.unwrap,
                    ),
                    { sinks, level: options.level ?? References.MinimumLogLevel.defaultValue(), filter: options.filter },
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
        const destination = yield* {
            stderr: Effect.succeed({}),
            file: UndefinedOr.match(file, { onDefined: Effect.succeed, onUndefined: () => Effect.map(logDirectory(resource.serviceName), (folder) => join(folder, `${resource.serviceName}.log`)) }).pipe(
                Effect.map((path) => ({
                    file: {
                        path,
                        rotation: {
                            ...rotation,
                            size: settings.size.pipe(
                                Result.getOrElse(Option.none),
                                Option.getOrElse(() => rotation?.size),
                            ),
                            age: settings.age.pipe(
                                Result.getOrElse(Option.none),
                                Option.getOrElse(() => rotation?.age),
                            ),
                            backups: settings.backups.pipe(
                                Result.getOrElse(Option.none),
                                Option.getOrElse(() => rotation?.backups),
                            ),
                        },
                    },
                })),
            ),
        }[settings.target.pipe(Result.getOrElse(Option.none), Option.getOrElse(Function.constant(target)))];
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
            Layer.provideMerge(
                NodeTelemetry.layer({
                    ...rest,
                    ...destination,
                    resource,
                    level: level ?? settings.level.pipe(Result.getOrElse(Option.none), Option.getOrElse(References.MinimumLogLevel.defaultValue)),
                    filter: { ...filter, ...settings.filter.pipe(Result.getOrElse(Option.none), Option.getOrElse(Record.empty<string, LogLevel.LogLevel>)) },
                }),
            ),
        );
    }, Layer.unwrap),
    logDirectory,
    configProvider: (name: string, ...preferences: readonly ConfigProvider.ConfigProvider[]) =>
        Array.reduce([...preferences, ConfigProvider.constantCase(ConfigProvider.fromEnv()), ConfigProvider.fromUnknown(Struct.Record(['HOME', 'USERPROFILE'], homedir()))], ConfigProvider.fromEnv().pipe(ConfigProvider.nested(name), ConfigProvider.constantCase), (chain, next) => ConfigProvider.orElse(chain, next)),
    teardown: ((exit, onExit) => (isInterrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit))) satisfies Runtime.Teardown,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
