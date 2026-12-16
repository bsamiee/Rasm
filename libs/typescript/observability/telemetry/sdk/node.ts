import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { OtelLogger, OtelMetrics, OtelTracer, Resource } from '@effect/opentelemetry';
import { layer } from '@effect/platform-node/NodeServices';
import { type DiagLogger, DiagLogLevel, diag, ROOT_CONTEXT, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, getNumberFromEnv, getStringFromEnv, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { ConfigurationModel, MetricProducerConfigModel } from '@opentelemetry/sdk-config';
import type { IMetricReader, PushMetricExporter } from '@opentelemetry/sdk-metrics';
import type { StartSdkFromConfigOptions, StartSdkFromEnvOptions } from '@opentelemetry/sdk-node';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, ConfigProvider, Context, Duration, Effect, Equal, Exit, Formatter, Function, Iterable, Layer, Logger, LogLevel, MutableHashMap, MutableRef, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { UserDirectories } from 'effect/persistence';
import { LogRecord } from '#/logs/record';
import { RotatingFile } from '#/logs/rotating-file.node';
import { SystemLog } from '#/logs/system';
import { NodeMetrics } from '#/metrics/node-metrics.node';
import { OtlpTelemetry } from '#/otlp';
import { OtelRuntime } from '#/sdk/otel-runtime';

// --- [TYPES] ---------------------------------------------------------------------------

interface NodeOptions extends Partial<Parameters<typeof LogRecord.layer>[1]> {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly file?: { readonly path: string; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined } | undefined;
    readonly metrics?: Parameters<typeof NodeMetrics.layer>[0] | undefined;
    readonly sdk?: StartSdkFromEnvOptions | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIAG_LEVELS: Record<keyof DiagLogger, LogLevel.Severity> = { error: 'Error', warn: 'Warn', info: 'Info', debug: 'Debug', verbose: 'Trace' };
const TEMPORALITIES: Record.ReadonlyRecord<string, OtelMetrics.TemporalityPreference> = { delta: 'delta', low_memory: 'delta' };
const METRIC_EXPORTERS = {
    grpc: () => import('@opentelemetry/exporter-metrics-otlp-grpc').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/json': () => import('@opentelemetry/exporter-metrics-otlp-http').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/protobuf': () => import('@opentelemetry/exporter-metrics-otlp-proto').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
} satisfies Record<string, () => Promise<PushMetricExporter>>;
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

const attachEffectProducer = (target: { producers?: MetricProducerConfigModel[] | null | undefined }, effect: Record.ReadonlyRecord<string, string>): void => {
    Object.assign(target, { producers: Array.unionWith(target.producers ?? [], [{ effect }], (left, right) => 'effect' in left && 'effect' in right) });
};

const startSdk = (launch: { readonly start: () => { readonly shutdown: () => Promise<void> }; readonly signals: Parameters<typeof OtelRuntime.claim>[0]; readonly diagLevel: () => DiagLogLevel; readonly metricsStarted: Effect.Effect<void>; readonly shutdownTimeout: Duration.Input }) =>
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
                    onSome: (keys) =>
                        Effect.sync(() => {
                            diag.setLogger(diagnostics, { logLevel: launch.diagLevel(), suppressOverrideMessage: true });
                            return stop(OtelRuntime.readGlobal('diag'));
                        }).pipe(Effect.tap(() => (Array.contains(keys, 'metrics') ? launch.metricsStarted : Effect.void))),
                },
            );
        }),
        Function.identity,
    ).pipe(Effect.asVoid);

const activeSignalsLayer = Effect.fnUntraced(function* (options: NodeOptions, instrumentations: StartSdkFromEnvOptions['instrumentations']) {
    const [traceSdk, metricsSdk, logsSdk] = yield* Effect.all(
        [
            importModule(() => import('@opentelemetry/sdk-trace'), '@opentelemetry/sdk-trace').pipe(Effect.tapError(warnFailure), Effect.option),
            importModule(() => import('@opentelemetry/sdk-metrics'), '@opentelemetry/sdk-metrics').pipe(Effect.tapError(warnFailure), Effect.option),
            importModule(() => import('@opentelemetry/sdk-logs'), '@opentelemetry/sdk-logs').pipe(Effect.tapError(warnFailure), Effect.option),
        ],
        { concurrency: 'unbounded' },
    );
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
        ...Array.liftPredicate(() => Option.exists(metricsSdk, ({ MeterProvider }) => OtelRuntime.slots.metrics.read() instanceof MeterProvider))(NodeMetrics.layer(options.metrics)),
        ...Option.flatMap(logsSdk, ({ LoggerProvider }) => Option.liftPredicate(OtelRuntime.slots.logs.read(), (provider) => provider instanceof LoggerProvider)).pipe(
            Option.map((provider) => Layer.provide(OtelLogger.layer({}), Layer.succeed(OtelLogger.OtelLoggerProvider, provider))),
            Option.toArray,
        ),
    );
});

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
                            const exporters = yield* Effect.mapError(OtlpTelemetry.exporters, (error) => new Cause.UnknownError(error, error.message));
                            const resourceContext = yield* Layer.build(Resource.layerEmpty);
                            const metricsSdk = importModule(() => import('@opentelemetry/sdk-metrics'), 'OpenTelemetry metric readers');
                            const interval = Math.max(0, getNumberFromEnv('OTEL_METRIC_EXPORT_INTERVAL') ?? 0) || 60_000;
                            const timing = { exportIntervalMillis: interval, exportTimeoutMillis: Math.min(Math.max(0, getNumberFromEnv('OTEL_METRIC_EXPORT_TIMEOUT') ?? 0) || 30_000, interval) };
                            const producer = (temporality: OtelMetrics.TemporalityPreference) => OtelMetrics.makeProducer(temporality).pipe(Effect.provide(resourceContext));
                            const readers: Record.ReadonlyRecord<string, Effect.Effect<{ readonly reader: IMetricReader; readonly start: Effect.Effect<void> }, Cause.UnknownError>> = {
                                prometheus: Effect.gen(function* () {
                                    const { PrometheusExporter } = yield* importModule(() => import('@opentelemetry/exporter-prometheus'), 'Prometheus metric exporter');
                                    const exporter = new PrometheusExporter({
                                        ...Option.fromUndefinedOr(getStringFromEnv('OTEL_EXPORTER_PROMETHEUS_HOST')).pipe(Option.bindTo('host'), Option.getOrUndefined),
                                        ...Option.fromUndefinedOr(getNumberFromEnv('OTEL_EXPORTER_PROMETHEUS_PORT')).pipe(Option.bindTo('port'), Option.getOrUndefined),
                                        metricProducers: [yield* producer('cumulative')],
                                        preventServerStart: true,
                                    });
                                    return { reader: exporter, start: Effect.tryPromise({ try: () => exporter.startServer(), catch: (cause) => new Cause.UnknownError(cause, 'Prometheus exporter server failed to start') }).pipe(Effect.ignore({ log: 'Warn' })) };
                                }),
                                console: Effect.gen(function* () {
                                    const { ConsoleMetricExporter, PeriodicExportingMetricReader } = yield* metricsSdk;
                                    return { reader: new PeriodicExportingMetricReader({ exporter: new ConsoleMetricExporter(), metricProducers: [yield* producer('cumulative')], ...timing }), start: Effect.void };
                                }),
                                otlp: Effect.gen(function* () {
                                    const { AggregationTemporality, InstrumentType, PeriodicExportingMetricReader } = yield* metricsSdk;
                                    const requested = (getStringFromEnv('OTEL_EXPORTER_OTLP_METRICS_PROTOCOL') ?? getStringFromEnv('OTEL_EXPORTER_OTLP_PROTOCOL'))?.trim() ?? 'http/protobuf';
                                    const protocol = yield* Effect.fromOption(Array.findFirst(Struct.keys(METRIC_EXPORTERS), Equal.equals(requested))).pipe(
                                        Effect.catch(() => Effect.logWarning('Unsupported OTLP metrics protocol, using http/protobuf').pipe(Effect.annotateLogs({ requested }), Effect.as('http/protobuf' as const))),
                                    );
                                    const exporter = yield* Effect.tryPromise({ try: (): Promise<PushMetricExporter> => METRIC_EXPORTERS[protocol](), catch: (cause) => new Cause.UnknownError(cause, `OTLP ${protocol} metric exporter failed to initialize`) });
                                    return { reader: new PeriodicExportingMetricReader({ exporter, metricProducers: [yield* producer(exporter.selectAggregationTemporality?.(InstrumentType.COUNTER) === AggregationTemporality.DELTA ? 'delta' : 'cumulative')], ...timing }), start: Effect.void };
                                }),
                            };
                            const built = yield* Effect.filterMapEffect(overrides.metricReaders === undefined ? exporters.METRICS : [], (name) =>
                                Record.get(readers, name).pipe(
                                    Option.getOrElse(() => Effect.fail(new Cause.UnknownError(name, `OTEL_METRICS_EXPORTER value ${name} unsupported`))),
                                    Effect.tapError(warnFailure),
                                    Effect.result,
                                ),
                            );
                            const metricReaders = overrides.metricReaders ?? built.map(Struct.get('reader'));
                            const active = { spanProcessors: (overrides.spanProcessors ?? exporters.TRACES).length > 0, logRecordProcessors: (overrides.logRecordProcessors ?? exporters.LOGS).length > 0 };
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
                                            metricReaders,
                                            logLevel: DiagLogLevel[Math.min(diagLevel, DiagLogLevel.WARN)] ?? 'WARN',
                                            resourceAttributes: { ...Resource.configToAttributes(options.resource), ...overrides.resourceAttributes },
                                        }),
                                    signals: Struct.pick(OtelRuntime.slots, ['trace', 'metrics', 'logs']),
                                    diagLevel: Function.constant(diagLevel),
                                    metricsStarted: Effect.forEach(built, Struct.get('start'), { discard: true }),
                                    shutdownTimeout,
                                });
                                return yield* activeSignalsLayer(options, instrumentations);
                            }).pipe(Effect.tapError(() => Effect.forEach(built, ({ reader }) => OtelRuntime.shutdown(reader, shutdownTimeout, 'OpenTelemetry metric reader'), { concurrency: 'unbounded', discard: true })));
                            return yield* Record.some(active, Function.identity) || metricReaders.length > 0 ? launch : Effect.succeed(Layer.empty);
                        }),
                        onDefined: Effect.fnUntraced(function* (configFile: string) {
                            const [local, [{ startNodeSdk }, { config }, { mergeResourceAttributesConfig }], resourceContext] = yield* Effect.all(
                                [Effect.context<never>(), importModule(() => Promise.all([import('@opentelemetry/sdk-node'), import('@opentelemetry/api-config'), import('@opentelemetry/sdk-config')]), 'OpenTelemetry SDK packages for config file'), Layer.build(Resource.layerEmpty)],
                                { concurrency: 'unbounded' },
                            );
                            const producers = Context.merge(local, resourceContext);
                            const inspected = MutableRef.make(Option.none<ConfigurationModel>());
                            const started = yield* Effect.exit(
                                startSdk({
                                    start: () =>
                                        startNodeSdk({
                                            componentProviderRegistries: [
                                                {
                                                    MetricProducer: {
                                                        effect: (_registry, properties) =>
                                                            Option.liftPredicate(properties['temporality'], Predicate.isString).pipe(
                                                                Option.flatMap((key) => Record.get(TEMPORALITIES, key)),
                                                                Option.getOrElse(Function.constant<OtelMetrics.TemporalityPreference>('cumulative')),
                                                                OtelMetrics.makeProducer,
                                                                Effect.runSyncWith(producers),
                                                            ),
                                                    },
                                                },
                                            ] satisfies StartSdkFromConfigOptions['componentProviderRegistries'],
                                            customizeConfig: (model) => {
                                                MutableRef.set(inspected, Option.some(model));
                                                (model.meter_provider?.readers ?? []).forEach(({ periodic, pull }) => {
                                                    Array.fromNullishOr(periodic).forEach((reader) => {
                                                        attachEffectProducer(reader, {
                                                            temporality: reader.exporter.otlp_http?.temporality_preference ?? reader.exporter.otlp_grpc?.temporality_preference ?? reader.exporter['otlp_file/development']?.temporality_preference ?? reader.exporter.console?.temporality_preference ?? 'cumulative',
                                                        });
                                                    });
                                                    Array.fromNullishOr(pull).forEach((reader) => {
                                                        attachEffectProducer(reader, {});
                                                    });
                                                });
                                                const existing = new Set((mergeResourceAttributesConfig(model.resource?.attributes ?? undefined, model.resource?.attributes_list) ?? []).filter(({ value }) => value !== null).map(Struct.get('name')));
                                                const additions = Record.collect(
                                                    Record.filterMap(Resource.configToAttributes(options.resource), (raw, name) => (existing.has(name) ? Result.failVoid : Result.mapError(decodeAttribute(globalThis.Array.isArray(raw) ? raw.filter(Predicate.isNotNullish) : raw), Function.constVoid))),
                                                    (name, value) => ({ name, value }),
                                                );
                                                Object.assign(model, { resource: { ...model.resource, attributes: [...(model.resource?.attributes ?? []), ...additions] } });
                                            },
                                        }),
                                    signals: { ...Struct.pick(OtelRuntime.slots, ['trace', 'metrics', 'logs']), config: { read: () => config.getConfigProvider(), disable: () => config.disable() } },
                                    diagLevel: () =>
                                        inspected.pipe(
                                            MutableRef.get,
                                            Option.flatMapNullishOr(Struct.get('log_level')),
                                            Option.flatMap((level) => Option.firstSomeOf([Record.get(CONFIG_DIAG_LEVELS, level), Option.fromUndefinedOr(diagLogLevelFromString(level.replace(/[2-4]$/v, '')))])),
                                            Option.getOrElse(diagLevelFromEnv),
                                        ),
                                    metricsStarted: Effect.void,
                                    shutdownTimeout,
                                }),
                            );
                            const model = yield* Effect.fromOption(MutableRef.get(inspected), () => new Cause.UnknownError(configFile, 'OpenTelemetry config file failed to load, SDK disabled'));
                            return yield* model.disabled === true ? Effect.succeed(Layer.empty) : Effect.andThen(started, activeSignalsLayer(options, options.sdk?.instrumentations));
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
