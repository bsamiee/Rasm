import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import * as OtelLogger from '@effect/opentelemetry/OtelLogger';
import * as OtelMetrics from '@effect/opentelemetry/OtelMetrics';
import * as OtelTracer from '@effect/opentelemetry/OtelTracer';
import * as Resource from '@effect/opentelemetry/Resource';
import { type DiagLogger, DiagLogLevel, diag, ROOT_CONTEXT, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, getStringFromEnv, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { ConfigurationModel, MetricProducerConfigModel } from '@opentelemetry/sdk-config';
import type { IMetricReader, PushMetricExporter } from '@opentelemetry/sdk-metrics';
import type { StartSdkFromConfigOptions, StartSdkFromEnvOptions } from '@opentelemetry/sdk-node';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, ConfigProvider, Context, Duration, Effect, Equal, Exit, Formatter, Function, Layer, Logger, LogLevel, Match, MutableRef, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaTransformation, type Scope, String, Struct } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { UserDirectories } from 'effect/persistence';
import { LogFilter } from '#/log-filter';
import { LogRecord } from '#/log-record';
import { NodeMetrics } from '#/node-metrics';
import { OtelRuntime } from '#/otel-runtime';
import { RotatingFile } from '#/rotating-file';
import { SystemLog } from '#/system-log';

// --- [TYPES] ---------------------------------------------------------------------------

interface NodeOptions {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly file?: { readonly path: string; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined } | undefined;
    readonly sinks?: readonly (Logger.Logger<unknown, unknown> | Effect.Effect<Logger.Logger<unknown, unknown>, never, Scope.Scope>)[] | undefined;
    readonly metrics?: Parameters<typeof NodeMetrics.layer>[0] | undefined;
    readonly sdk?: StartSdkFromEnvOptions | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXPORTERS = { traces: ['otlp', 'console'], metrics: ['otlp', 'console', 'prometheus'], logs: ['otlp', 'console'] } as const;
const DIAG_LEVELS: Record<keyof DiagLogger, LogLevel.Severity> = { error: 'Error', warn: 'Warn', info: 'Info', debug: 'Debug', verbose: 'Trace' };
const TEMPORALITIES: Record.ReadonlyRecord<string, OtelMetrics.TemporalityPreference> = { delta: 'delta', lowmemory: 'delta', low_memory: 'delta' };
const METRIC_EXPORTERS = {
    grpc: () => import('@opentelemetry/exporter-metrics-otlp-grpc').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/json': () => import('@opentelemetry/exporter-metrics-otlp-http').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/protobuf': () => import('@opentelemetry/exporter-metrics-otlp-proto').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
} satisfies Record<string, () => Promise<PushMetricExporter>>;
const CONFIG_DIAG_LEVELS: Record.ReadonlyRecord<string, DiagLogLevel> = { trace: DiagLogLevel.ALL, trace2: DiagLogLevel.VERBOSE, trace3: DiagLogLevel.VERBOSE, trace4: DiagLogLevel.VERBOSE, fatal: DiagLogLevel.NONE, fatal2: DiagLogLevel.NONE, fatal3: DiagLogLevel.NONE, fatal4: DiagLogLevel.NONE };

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const MetricProtocol = Token.pipe(Schema.decodeTo(Schema.Literals(Struct.keys(METRIC_EXPORTERS))));
const LogTarget = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));
const PositiveInt = Schema.Trim.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))));
const ConfigAttributeValue = Schema.Union([Schema.String, Schema.Finite, Schema.Boolean, Schema.String.pipe(Schema.Array, Schema.mutable), Schema.Finite.pipe(Schema.Array, Schema.mutable), Schema.Boolean.pipe(Schema.Array, Schema.mutable)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const importModule = <A>(load: () => Promise<A>, subject: string) => Effect.tryPromise({ try: load, catch: (cause) => new Cause.UnknownError(cause, `${subject} unavailable`) });
const warnFailure = (error: Cause.UnknownError) => Effect.logWarning(error.message, Cause.fail(error));
const isInterrupted = (exit: Exit.Exit<unknown, unknown>) => Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause);
const readPositiveInt = (variable: string, fallback: number) => Config.schema(PositiveInt, variable).pipe(Effect.orElseSucceed(Function.constant(fallback)));
const readDiagLevel = Config.schema(Token, 'OTEL_LOG_LEVEL').pipe(Effect.map(diagLogLevelFromString), Effect.filterOrFail(Predicate.isNotUndefined), Effect.orElseSucceed(Function.constant(DiagLogLevel.WARN)));
const temporalityOf = (preference: string | null | undefined) =>
    Option.fromNullishOr(preference).pipe(
        Option.flatMap((key) => Record.get(TEMPORALITIES, key)),
        Option.getOrElse(Function.constant<OtelMetrics.TemporalityPreference>('cumulative')),
    );

const attachEffectProducer = (target: { producers?: MetricProducerConfigModel[] | null | undefined }, effect: Record.ReadonlyRecord<string, string>): void => {
    Object.assign(target, { producers: Array.unionWith(target.producers ?? [], [{ effect }], (left, right) => 'effect' in left && 'effect' in right) });
};

const readExporters = Effect.fnUntraced(function* <Signal extends keyof typeof EXPORTERS>(signal: Signal) {
    const variable = `OTEL_${String.toUpperCase(signal)}_EXPORTER`;
    const values = yield* Config.Array(Token, variable).pipe(Effect.map(Array.filter(String.isNonEmpty)), Effect.orElseSucceed(Array.empty<string>));
    const [valid, unsupported] = Array.partition(
        Array.dedupe(values).filter(() => !Array.contains(values, 'none')),
        (value) => Result.liftPredicate(value, Schema.is(Schema.Literals(EXPORTERS[signal])), Function.identity),
    );
    yield* Effect.logWarning(`${variable} contains unsupported exporter values`).pipe(Effect.annotateLogs({ variable, unsupported }), Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(unsupported))));
    return valid;
});

const createDiagLogger = (local: Context.Context<never>): DiagLogger => {
    const seen = new Set<string>();
    const run = Effect.runSyncWith(Context.add(local, References.MinimumLogLevel, 'Trace'));
    const remember = (key: string) =>
        Effect.sync(() => {
            const fresh = seen.size < seen.add(key).size;
            seen.values()
                .take(Math.max(0, seen.size - 256))
                .forEach((oldest) => {
                    seen.delete(oldest);
                });
            return fresh;
        });
    return Record.map(DIAG_LEVELS, (severity) => (message: string, ...args: unknown[]) => {
        run(Effect.logWithLevel(severity)(message, ...args).pipe(Effect.when(remember(`${severity}:${Formatter.format(message)}`))));
    });
};

const restoreDiag = (active: unknown, prior: unknown) =>
    Effect.sync(() =>
        Option.match(Option.fromUndefinedOr(prior), {
            onNone: () => diag.disable(),
            onSome: (logger) => OtelRuntime.writeGlobal('diag', logger),
        }),
    ).pipe(Effect.when(Effect.sync(() => active !== undefined && OtelRuntime.readGlobal('diag') === active)));

const startSdk = (launch: { readonly start: () => { readonly shutdown: () => Promise<void> }; readonly signals: Parameters<typeof OtelRuntime.claim>[0]; readonly diagLevel: () => DiagLogLevel; readonly metricsStarted: Effect.Effect<void>; readonly shutdownTimeout: Duration.Input }) =>
    Effect.acquireRelease(
        Effect.gen(function* () {
            const diagnostics = createDiagLogger(yield* Effect.context<never>());
            const priorDiag = OtelRuntime.readGlobal('diag');
            const { sdk, owned, release } = OtelRuntime.claim({ ...launch.signals, ...Struct.pick(OtelRuntime.slots, ['propagation', 'context']) }, launch.start);
            const installedDiag = OtelRuntime.readGlobal('diag');
            const stop = (activeDiag: unknown) => OtelRuntime.shutdown(sdk, launch.shutdownTimeout, 'OpenTelemetry SDK').pipe(Effect.ensuring(Effect.sync(release)), Effect.ensuring(restoreDiag(activeDiag, priorDiag)));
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
                        }).pipe(Effect.tap(() => Effect.when(launch.metricsStarted, Effect.succeed(Array.contains(keys, 'metrics'))))),
                },
            );
        }),
        Function.identity,
    ).pipe(Effect.asVoid);

const activeSignalsLayer = Effect.fnUntraced(function* (options: NodeOptions, instrumentations: StartSdkFromEnvOptions['instrumentations']) {
    const [{ TracerProvider }, { MeterProvider }, { LoggerProvider }] = yield* Effect.promise(() => Promise.all([import('@opentelemetry/sdk-trace'), import('@opentelemetry/sdk-metrics'), import('@opentelemetry/sdk-logs')]));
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
        ...Array.liftPredicate(() => OtelRuntime.slots.trace.read() instanceof TracerProvider)(OtelTracer.layerGlobal),
        ...Array.liftPredicate(() => OtelRuntime.slots.metrics.read() instanceof MeterProvider)(NodeMetrics.layer(options.metrics)),
        ...Array.liftPredicate((provider: unknown) => provider instanceof LoggerProvider)(OtelRuntime.slots.logs.read()).map((provider) => Layer.provide(OtelLogger.layer({}), Layer.succeed(OtelLogger.OtelLoggerProvider, provider))),
    );
});

const buildMetricReaders = Effect.fnUntraced(function* (names: readonly (typeof EXPORTERS.metrics)[number][]) {
    const resource = yield* Layer.build(Resource.layerEmpty);
    const producer = (temporality: OtelMetrics.TemporalityPreference) => OtelMetrics.makeProducer(temporality).pipe(Effect.provide(resource));
    const periodic = yield* Effect.cached(
        Effect.all({
            sdk: importModule(() => import('@opentelemetry/sdk-metrics'), 'OpenTelemetry metric readers'),
            interval: readPositiveInt('OTEL_METRIC_EXPORT_INTERVAL', 60_000),
            timeout: readPositiveInt('OTEL_METRIC_EXPORT_TIMEOUT', 30_000),
        }).pipe(Effect.map(({ sdk, interval, timeout }) => ({ ...sdk, timing: { exportIntervalMillis: interval, exportTimeoutMillis: Math.min(timeout, interval) } }))),
    );
    const readers: Record<(typeof EXPORTERS.metrics)[number], Effect.Effect<{ readonly reader: IMetricReader; readonly start: Effect.Effect<void> }, Cause.UnknownError>> = {
        prometheus: Effect.gen(function* () {
            const [{ PrometheusExporter }, host, port] = yield* Effect.all(
                [
                    importModule(() => import('@opentelemetry/exporter-prometheus'), 'Prometheus metric exporter'),
                    Config.schema(Schema.Trim.check(Schema.isNonEmpty()), 'OTEL_EXPORTER_PROMETHEUS_HOST').pipe(Effect.option),
                    Config.schema(PositiveInt.check(Schema.isLessThanOrEqualTo(65_535)), 'OTEL_EXPORTER_PROMETHEUS_PORT').pipe(
                        Config.option,
                        Effect.tapError((error) => Effect.logWarning('OTEL_EXPORTER_PROMETHEUS_PORT invalid, using default', Cause.fail(error))),
                        Effect.orElseSucceed(Option.none<number>),
                    ),
                ],
                { concurrency: 'unbounded' },
            );
            const exporter = new PrometheusExporter({ ...host.pipe(Option.bindTo('host'), Option.getOrUndefined), ...port.pipe(Option.bindTo('port'), Option.getOrUndefined), metricProducers: [yield* producer('cumulative')], preventServerStart: true });
            return { reader: exporter, start: Effect.tryPromise({ try: () => exporter.startServer(), catch: (cause) => new Cause.UnknownError(cause, 'Prometheus exporter server failed to start') }).pipe(Effect.ignore({ log: 'Warn' })) };
        }),
        console: Effect.gen(function* () {
            const { ConsoleMetricExporter, PeriodicExportingMetricReader, timing } = yield* periodic;
            return { reader: new PeriodicExportingMetricReader({ exporter: new ConsoleMetricExporter(), metricProducers: [yield* producer('cumulative')], ...timing }), start: Effect.void };
        }),
        otlp: Effect.gen(function* () {
            const { PeriodicExportingMetricReader, timing } = yield* periodic;
            const protocol = yield* Config.schema(MetricProtocol, 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL').pipe(
                Config.orElse(() => Config.schema(MetricProtocol, 'OTEL_EXPORTER_OTLP_PROTOCOL')),
                Config.withDefault('http/protobuf'),
                Effect.catch((error) => Effect.logWarning('OTEL_EXPORTER_OTLP_METRICS_PROTOCOL unrecognized, using http/protobuf', Cause.fail(error)).pipe(Effect.as('http/protobuf' as const))),
            );
            const exporter = yield* Effect.tryPromise({ try: (): Promise<PushMetricExporter> => METRIC_EXPORTERS[protocol](), catch: (cause) => new Cause.UnknownError(cause, `OTLP ${protocol} metric exporter failed to initialize`) });
            const temporality = yield* Config.schema(Token, 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE').pipe(Effect.option, Effect.map(Option.getOrUndefined), Effect.map(temporalityOf));
            return { reader: new PeriodicExportingMetricReader({ exporter, metricProducers: [yield* producer(temporality)], ...timing }), start: Effect.void };
        }),
    };
    const built = yield* Effect.filterMapEffect(names, (name) => readers[name].pipe(Effect.tapError(warnFailure), Effect.result));
    return { readers: built.map(Struct.get('reader')), start: Effect.forEach(built, Struct.get('start'), { discard: true }) };
});

const startFromEnv = Effect.fnUntraced(function* (options: NodeOptions, shutdownTimeout: Duration.Input) {
    const { instrumentations, ...overrides } = options.sdk ?? {};
    const named = yield* Effect.all({ traces: readExporters('traces'), metrics: readExporters('metrics'), logs: readExporters('logs') }).pipe(
        Effect.when(Config.schema(Token, 'OTEL_SDK_DISABLED').pipe(Effect.map(Predicate.not(Equal.equals('true'))), Effect.orElseSucceed(Function.constTrue))),
        Effect.map(Option.getOrElse(() => Record.map(EXPORTERS, () => []))),
    );
    const built = yield* buildMetricReaders(overrides.metricReaders === undefined ? named.metrics : []);
    const metricReaders = overrides.metricReaders ?? built.readers;
    const active = { spanProcessors: (overrides.spanProcessors ?? named.traces).length > 0, logRecordProcessors: (overrides.logRecordProcessors ?? named.logs).length > 0 };
    const launch = Effect.gen(function* () {
        const [envLevel, { startNodeSdk }] = yield* Effect.all([readDiagLevel, importModule(() => import('@opentelemetry/sdk-node'), 'OpenTelemetry Node SDK')], { concurrency: 'unbounded' });
        const diagLevel = diagLogLevelFromString(overrides.logLevel?.trim()) ?? envLevel;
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
            metricsStarted: built.start,
            shutdownTimeout,
        });
        return yield* activeSignalsLayer(options, instrumentations);
    }).pipe(Effect.tapError(() => Effect.forEach(built.readers, (reader) => OtelRuntime.shutdown(reader, shutdownTimeout, 'OpenTelemetry metric reader'), { concurrency: 'unbounded', discard: true })));
    return yield* launch.pipe(Effect.when(Effect.succeed(Record.some(active, Function.identity) || metricReaders.length > 0)), Effect.map(Option.getOrElse(() => Layer.empty)));
});

const startFromConfigFile = Effect.fnUntraced(function* (configFile: string, options: NodeOptions, shutdownTimeout: Duration.Input) {
    const [local, envLevel, [{ startNodeSdk }, { config }, { mergeResourceAttributesConfig }], resource] = yield* Effect.all(
        [Effect.context<never>(), readDiagLevel, importModule(() => Promise.all([import('@opentelemetry/sdk-node'), import('@opentelemetry/api-config'), import('@opentelemetry/sdk-config')]), 'OpenTelemetry SDK packages for config file'), Layer.build(Resource.layerEmpty)],
        { concurrency: 'unbounded' },
    );
    const producers = Context.merge(local, resource);
    const inspected = MutableRef.make(Option.none<ConfigurationModel>());
    const customizeConfig = (model: ConfigurationModel): void => {
        MutableRef.set(inspected, Option.some(model));
        (model.meter_provider?.readers ?? []).forEach(({ periodic, pull }) => {
            Array.fromNullishOr(periodic).forEach((reader) => {
                attachEffectProducer(reader, { temporality: temporalityOf(reader.exporter.otlp_http?.temporality_preference ?? reader.exporter.otlp_grpc?.temporality_preference ?? reader.exporter['otlp_file/development']?.temporality_preference ?? reader.exporter.console?.temporality_preference) });
            });
            Array.fromNullishOr(pull).forEach((reader) => {
                attachEffectProducer(reader, {});
            });
        });
        const existing = new Set((mergeResourceAttributesConfig(model.resource?.attributes ?? undefined, model.resource?.attributes_list) ?? []).filter(({ value }) => value !== null).map(Struct.get('name')));
        const additions = Record.collect(
            Record.filterMap(Resource.configToAttributes(options.resource), (raw, name) => (existing.has(name) ? Result.failVoid : Result.mapError(Schema.decodeResult(ConfigAttributeValue)(globalThis.Array.isArray(raw) ? raw.filter(Predicate.isNotNullish) : raw), Function.constVoid))),
            (name, value) => ({ name, value }),
        );
        Object.assign(model, { resource: { ...model.resource, attributes: [...(model.resource?.attributes ?? []), ...additions] } });
    };
    const started = yield* Effect.exit(
        startSdk({
            start: () =>
                startNodeSdk({
                    componentProviderRegistries: [{ MetricProducer: { effect: (_registry, properties) => Effect.runSyncWith(producers)(OtelMetrics.makeProducer(properties['temporality'] === 'delta' ? 'delta' : 'cumulative')) } }] satisfies StartSdkFromConfigOptions['componentProviderRegistries'],
                    customizeConfig,
                }),
            signals: { ...Struct.pick(OtelRuntime.slots, ['trace', 'metrics', 'logs']), config: { read: () => config.getConfigProvider(), disable: () => config.disable() } },
            diagLevel: () =>
                MutableRef.get(inspected).pipe(
                    Option.flatMapNullishOr(Struct.get('log_level')),
                    Option.flatMap((level) => Option.firstSomeOf([Record.get(CONFIG_DIAG_LEVELS, level), Option.fromUndefinedOr(diagLogLevelFromString(level.replace(/[2-4]$/u, '')))])),
                    Option.getOrElse(Function.constant(envLevel)),
                ),
            metricsStarted: Effect.void,
            shutdownTimeout,
        }),
    );
    return yield* inspected.pipe(
        MutableRef.get,
        Option.match({
            onNone: () => new Cause.UnknownError(configFile, 'OpenTelemetry config file failed to load, SDK disabled'),
            onSome: (model) =>
                Match.value(model).pipe(
                    Match.when({ disabled: true }, () => Effect.succeed(Layer.empty)),
                    Match.orElse(() => Effect.andThen(started, activeSignalsLayer(options, options.sdk?.instrumentations))),
                ),
        }),
    );
});

const systemLogLayer = (record: ReturnType<typeof LogRecord.make>, serviceName: string, filter: { readonly level: LogLevel.LogLevel; readonly scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel> }) =>
    Effect.serviceOption(SystemLog).pipe(
        Effect.map(Option.map((log) => log.open(serviceName))),
        Effect.flatMap(Effect.transposeOption),
        Effect.map(
            Option.match({
                onNone: () => LogFilter.layer(filter),
                onSome: (writeLine) =>
                    Layer.merge(
                        Logger.layer(
                            [
                                Logger.make((entry: Logger.Options<unknown>) => {
                                    Array.liftPredicate((level: LogLevel.LogLevel): level is LogLevel.Severity => level !== 'All' && level !== 'None')(entry.logLevel).forEach((severity) => {
                                        const formatted = record.log(entry);
                                        writeLine(formatted.scope ?? serviceName, severity, () => LogRecord.formatText(formatted));
                                    });
                                }),
                            ],
                            { mergeWithExisting: true },
                        ),
                        Layer.succeed(References.MinimumLogLevel, 'Trace'),
                    ).pipe(Layer.provideMerge(LogFilter.layer({ ...filter, enforceFloor: true }))),
            }),
        ),
        Effect.catch((error) => Effect.logWarning('system log unavailable', Cause.fail(error)).pipe(Effect.as(LogFilter.layer(filter)))),
        Layer.unwrap,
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

const layer = (options: NodeOptions): Layer.Layer<never> => {
    const { resource, file } = options;
    const path = Option.map(Option.fromUndefinedOr(file), Struct.get('path'));
    const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
    const json = Logger.map(record, Formatter.formatJson);
    const pretty = Logger.consolePrettyTty();
    const sinks: NonNullable<NodeOptions['sinks']> =
        options.sinks ??
        Option.match(Option.fromUndefinedOr(file), {
            onNone: () => [Logger.withConsoleError(json)],
            onSome: ({ path: target, rotation }) => [
                RotatingFile.toLogger(json, target, rotation),
                ...Array.liftPredicate(() => process.stderr.isTTY)(
                    Logger.make((entry: Logger.Options<unknown>) => {
                        Array.liftPredicate(({ logLevel }: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn'))(entry).forEach(pretty.log);
                    }),
                ),
            ],
        });
    const hooks = Effect.gen(function* () {
        const services = yield* Effect.context<never>();
        const report = { compact: true, excludeEnv: true, reportOnFatalError: true, reportOnUncaughtException: true, ...Option.match(path, { onNone: () => ({ filename: 'stderr' }), onSome: (target) => ({ directory: dirname(target), filename: `${parse(target).name}.report.json` }) }) };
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
        Layer.provideMerge(systemLogLayer(record, resource.serviceName, { level: options.level ?? References.MinimumLogLevel.defaultValue(), scopes: options.filter ?? {} })),
        Layer.provideMerge(
            Option.match(Option.fromUndefinedOr(getStringFromEnv('OTEL_CONFIG_FILE')), {
                onNone: () => startFromEnv(options, options.shutdownTimeout ?? Duration.seconds(3)),
                onSome: (configFile) => startFromConfigFile(configFile, options, options.shutdownTimeout ?? Duration.seconds(3)),
            }).pipe(
                Effect.catch((error) => warnFailure(error).pipe(Effect.as(Layer.empty))),
                Layer.unwrap,
            ),
        ),
        Layer.provideMerge([LogRecord.layer(sinks), Layer.succeed(Logger.LogToStderr, true), envContextLayer]),
    );
};

const layerFromConfig = Effect.fnUntraced(function* (options: Omit<NodeOptions, 'file'> & { readonly target: typeof LogTarget.Type; readonly file?: string | undefined; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined }): Effect.fn.Return<Layer.Layer<never>> {
    const { resource, target, level, filter, file, rotation, ...rest } = options;
    const settings = yield* Effect.all(
        {
            level: Config.schema(LogFilter.Level, 'level').pipe(Config.option, Config.nested('log')),
            filter: Config.schema(LogFilter.Scopes, 'filter').pipe(Config.option, Config.nested('log')),
            target: Config.schema(LogTarget, 'target').pipe(Config.option, Config.nested('log')),
            size: Config.schema(RotatingFile.Size, 'size').pipe(Config.option, Config.nested('log')),
            age: Config.schema(RotatingFile.Age, 'age').pipe(Config.option, Config.nested('log')),
            backups: Config.schema(RotatingFile.Backups, 'backups').pipe(Config.option, Config.nested('log')),
        },
        { mode: 'result' },
    );
    const directory = process.platform === 'darwin' ? Effect.map(UserDirectories.make().home, (home) => join(home, 'Library', 'Logs', resource.serviceName)) : UserDirectories.make().state(resource.serviceName);
    const destination = yield* {
        stderr: Effect.succeed({}),
        file: Option.match(Option.fromUndefinedOr(file), {
            onSome: Effect.succeed,
            onNone: () =>
                directory.pipe(
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.provideService(directory, ConfigProvider.ConfigProvider, ConfigProvider.fromEnv({ env: { ...process.env, HOME: homedir(), USERPROFILE: homedir() } }))),
                    Effect.orDie,
                    Effect.map((folder) => join(folder, `${resource.serviceName}.log`)),
                ),
        }).pipe(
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
            layer({
                ...rest,
                ...destination,
                resource,
                level: level ?? settings.level.pipe(Result.getOrElse(Option.none), Option.getOrElse(References.MinimumLogLevel.defaultValue)),
                filter: { ...filter, ...settings.filter.pipe(Result.getOrElse(Option.none), Option.getOrElse(Record.empty<string, LogLevel.LogLevel>)) },
            }),
        ),
    );
}, Layer.unwrap);

const NodeTelemetry = { layer, layerFromConfig, teardown: ((exit, onExit) => (isInterrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit))) satisfies Runtime.Teardown } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
