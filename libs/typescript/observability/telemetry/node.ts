import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import * as NodeSdk from '@effect/opentelemetry/NodeSdk';
import * as OtelLogger from '@effect/opentelemetry/OtelLogger';
import * as OtelMetrics from '@effect/opentelemetry/OtelMetrics';
import * as OtelTracer from '@effect/opentelemetry/OtelTracer';
import * as Resource from '@effect/opentelemetry/Resource';
import { context, type DiagLogger, DiagLogLevel, diag, logs, metrics, propagation, ROOT_CONTEXT, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, getStringFromEnv, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { ConfigurationModel, mergeResourceAttributesConfig, MetricProducerConfigModel } from '@opentelemetry/sdk-config';
import type * as SdkMetrics from '@opentelemetry/sdk-metrics';
import type { IMetricReader, MetricProducer, PushMetricExporter } from '@opentelemetry/sdk-metrics';
import type { StartSdkFromConfigOptions, StartSdkFromEnvOptions } from '@opentelemetry/sdk-node';
import { ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, ConfigProvider, Context, Duration, Effect, Equal, Exit, Formatter, Function, Layer, Logger, LogLevel, Match, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaTransformation, type Scope, String, Struct } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { PrometheusMetrics } from 'effect/observability';
import { UserDirectories } from 'effect/persistence';
import { LogFilter } from '#/log-filter';
import { LogRecord } from '#/log-record';
import { NodeMetrics } from '#/node-metrics';
import { OtelRuntime } from '#/otel-runtime';
import { RotatingFile } from '#/rotating-file';
import { SystemLog } from '#/system-log';

// --- [TYPES] ---------------------------------------------------------------------------

type Sink = Logger.Logger<unknown, unknown> | Effect.Effect<Logger.Logger<unknown, unknown>, never, Scope.Scope>;

interface OtelConfigGlobal {
    readonly getConfigProvider: () => unknown;
    readonly disable: () => void;
}

interface NodeOptions {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly file?: { readonly path: string; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined } | undefined;
    readonly sinks?: readonly Sink[] | undefined;
    readonly metrics?: false | Parameters<typeof NodeMetrics.layer>[0] | undefined;
    readonly sdk?: StartSdkFromEnvOptions | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUPPORTED_SIGNAL_EXPORTERS = {
    traces: new Set(['otlp', 'console']),
    metrics: new Set(['otlp', 'console', 'prometheus']),
    logs: new Set(['otlp', 'console']),
};
const DIAG_LEVELS: Record<keyof DiagLogger, LogLevel.Severity> = {
    error: 'Error',
    warn: 'Warn',
    info: 'Info',
    debug: 'Debug',
    verbose: 'Trace',
};
const METRIC_EXPORTERS = {
    grpc: () => import('@opentelemetry/exporter-metrics-otlp-grpc').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/json': () => import('@opentelemetry/exporter-metrics-otlp-http').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/protobuf': () => import('@opentelemetry/exporter-metrics-otlp-proto').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
} satisfies Record<string, () => Promise<PushMetricExporter>>;

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const NonEmptyToken = Token.check(Schema.isNonEmpty());
const PositiveInt = Schema.Trim.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))));
const Port = PositiveInt.check(Schema.isLessThanOrEqualTo(65_535));
const Target = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));
const MetricProtocol = Schema.Literals(Struct.keys(METRIC_EXPORTERS));
const ConfigAttributeValue = Schema.Union([Schema.String, Schema.Finite, Schema.Boolean, Schema.String.pipe(Schema.Array, Schema.mutable), Schema.Finite.pipe(Schema.Array, Schema.mutable), Schema.Boolean.pipe(Schema.Array, Schema.mutable)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveLogDirectory = (serviceName: string) => {
    const dirs = UserDirectories.make();
    const resolve = process.platform === 'darwin' ? Effect.map(dirs.home, (home) => join(home, 'Library', 'Logs', serviceName)) : dirs.state(serviceName);
    return resolve.pipe(
        Effect.catchReason('PlatformError', 'NotFound', () => {
            const home = homedir();
            return Effect.provideService(resolve, ConfigProvider.ConfigProvider, ConfigProvider.fromEnv({ env: { ...process.env, HOME: home, USERPROFILE: home } }));
        }),
        Effect.orDie,
    );
};

const readDiagLevel = Config.schema(NonEmptyToken, 'OTEL_LOG_LEVEL').pipe(Effect.map(diagLogLevelFromString), Effect.filterOrFail(Predicate.isNotUndefined), Effect.orElseSucceed(Function.constant(DiagLogLevel.WARN)));
const isInterrupted = <A, E>(exit: Exit.Exit<A, E>) => Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause);
const readPositiveInt = (variable: string, fallback: number) => Config.schema(PositiveInt, variable).pipe(Effect.orElseSucceed(Function.constant(fallback)));
const readLogSetting = <A>(setting: string, config: Config.Config<A>) => config.pipe(Config.option, Config.nested(setting), Config.nested('log'));
const readOption = <A>(result: Result.Result<Option.Option<A>, Config.ConfigError>): Option.Option<A> => Result.getOrElse(result, Option.none);
const shutdownNodeSdk = (sdk: { readonly shutdown: () => Promise<void> }, cleanup: () => void, timeout: Duration.Input) => OtelRuntime.shutdown(sdk, timeout, 'OpenTelemetry SDK shutdown failed', cleanup, 'OpenTelemetry SDK shutdown timed out');

const loadOptional = <A>(load: () => Promise<A>, message: string) =>
    Effect.tryPromise({
        try: load,
        catch: (cause) => new Cause.UnknownError(cause, message),
    }).pipe(
        Effect.tapError((error) => Effect.logWarning(message, Cause.fail(error))),
        Effect.option,
    );

const evictOldestKey = (seen: Set<string>): void => {
    const oldest = seen.values().next().value;
    const remove = oldest === undefined ? Function.constVoid : () => seen.delete(oldest);
    remove();
};

const createDiagLogger = (local: Context.Context<never>): DiagLogger => {
    const seen = new Set<string>();
    const run = Effect.runSyncWith(Context.add(local, References.MinimumLogLevel, 'Trace'));
    const emit = (key: string, severity: LogLevel.Severity, message: string, args: readonly unknown[]): void => {
        (seen.size >= 256 ? evictOldestKey : Function.constVoid)(seen);
        seen.add(key);
        run(Effect.logWithLevel(severity)(message, ...args));
    };
    return Record.map(DIAG_LEVELS, (severity) => (message: string, ...args: unknown[]) => {
        const key = `${severity}:${Predicate.isString(message) ? message : Formatter.format(message)}`;
        (seen.has(key) ? Function.constVoid : emit)(key, severity, message, args);
    });
};

const restoreDiagGlobal = (activeDiag: unknown, beforeDiag: unknown): void => {
    Option.toArray(activeDiag !== undefined && OtelRuntime.readGlobal('diag') === activeDiag ? Option.some(beforeDiag) : Option.none()).forEach((prior) => {
        Option.match(Option.fromUndefinedOr(prior), {
            onNone: () => diag.disable(),
            onSome: (restored) => {
                Option.fromUndefinedOr(OtelRuntime.readProperty(globalThis, OtelRuntime.GLOBAL_API_KEY))
                    .pipe(Option.filter(Predicate.isObject), Option.toArray)
                    .forEach((api) => {
                        Reflect.set(api, 'diag', restored);
                    });
            },
        });
    });
};

const acquireSdk = (config: { readonly otelConfig?: OtelConfigGlobal | undefined; readonly start: () => { readonly shutdown: () => Promise<void> }; readonly diagLevel: () => DiagLogLevel; readonly onMetricsStarted?: Effect.Effect<void> | undefined; readonly shutdownTimeout: Duration.Input }) =>
    Effect.acquireRelease(
        Effect.gen(function* () {
            const diagnostics = createDiagLogger(yield* Effect.context<never>());
            const { otelConfig } = config;
            const slots = [
                { key: 'trace', read: () => OtelRuntime.unwrapTracerProvider(trace.getTracerProvider()), disable: () => trace.disable(), countsAsStarted: true },
                { key: 'metrics', read: () => metrics.getMeterProvider(), disable: () => metrics.disable(), countsAsStarted: true },
                { key: 'logs', read: () => logs.getLoggerProvider(), disable: () => logs.disable(), countsAsStarted: true },
                ...(otelConfig === undefined ? [] : [{ key: 'config' as const, read: () => otelConfig.getConfigProvider(), disable: () => otelConfig.disable(), countsAsStarted: true }]),
                { key: 'propagation', read: () => OtelRuntime.readGlobal('propagation'), disable: () => propagation.disable(), countsAsStarted: false },
                { key: 'context', read: () => OtelRuntime.readGlobal('context'), disable: () => context.disable(), countsAsStarted: false },
            ] as const;
            const before = slots.map((slot) => slot.read());
            const beforeDiag = OtelRuntime.readGlobal('diag');
            const sdk = config.start();
            const owned = slots.map((slot, index) => {
                const value = slot.read();
                return { slot, value, owned: value !== undefined && value !== before[index] };
            });
            const installedDiag = OtelRuntime.readGlobal('diag');
            const cleanup = (activeDiag: unknown): void => {
                owned
                    .filter((entry) => entry.owned && entry.slot.read() === entry.value)
                    .forEach((entry) => {
                        entry.slot.disable();
                    });
                restoreDiagGlobal(activeDiag, beforeDiag);
            };
            const finish = owned.some((entry) => entry.slot.countsAsStarted && entry.owned)
                ? Effect.sync(() => {
                      diag.setLogger(diagnostics, { logLevel: config.diagLevel(), suppressOverrideMessage: true });
                      return OtelRuntime.readGlobal('diag');
                  }).pipe(
                      Effect.tap(() => (owned.some((entry) => entry.slot.key === 'metrics' && entry.owned) ? (config.onMetricsStarted ?? Effect.void) : Effect.void)),
                      Effect.map((activeDiag) => ({ sdk, started: true, cleanup: () => cleanup(activeDiag) })),
                  )
                : shutdownNodeSdk(sdk, () => cleanup(installedDiag === beforeDiag ? undefined : installedDiag), config.shutdownTimeout).pipe(Effect.as({ sdk, started: false, cleanup: Function.constVoid }));
            return yield* finish;
        }),
        ({ sdk, started, cleanup }) => (started ? shutdownNodeSdk(sdk, cleanup, config.shutdownTimeout) : Effect.void),
    );

const registerSdkInstrumentations = (instrumentations: StartSdkFromEnvOptions['instrumentations']) => {
    const flat = instrumentations?.flat() ?? [];
    return flat.length === 0
        ? Effect.void
        : loadOptional(() => import('@opentelemetry/instrumentation'), 'OpenTelemetry instrumentation registration unavailable').pipe(
              Effect.flatMap((loaded) =>
                  loaded.pipe(
                      Option.map(({ registerInstrumentations }) =>
                          Effect.acquireRelease(
                              Effect.sync(() => registerInstrumentations({ instrumentations: flat })),
                              (unregister) => Effect.sync(unregister),
                          ),
                      ),
                      Effect.transposeOption,
                      Effect.asVoid,
                  ),
              ),
          );
};

const makeTtyMirror = () => {
    const pretty = Logger.consolePrettyTty();
    return Logger.make((entry: Logger.Options<unknown>) => (LogLevel.isGreaterThanOrEqualTo(entry.logLevel, 'Warn') ? pretty.log(entry) : undefined));
};

const createOtlpMetricExporter = Effect.fnUntraced(function* () {
    const raw = yield* Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL').pipe(Config.orElse(Function.constant(Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_PROTOCOL'))), Effect.option);
    const recognized = Option.filter(raw, Schema.is(MetricProtocol));
    const protocol: keyof typeof METRIC_EXPORTERS = Option.getOrElse(recognized, () => 'http/protobuf');
    yield* Option.match(recognized, {
        onSome: Function.constant(Effect.void),
        onNone: () =>
            raw.pipe(
                Option.map((unknownProtocol) => Effect.logWarning('OTEL_EXPORTER_OTLP_METRICS_PROTOCOL unrecognized, using http/protobuf').pipe(Effect.annotateLogs({ protocol: unknownProtocol }))),
                Effect.transposeOption,
                Effect.asVoid,
            ),
    });
    return yield* Effect.tryPromise({
        try: METRIC_EXPORTERS[protocol],
        catch: (cause) => new Cause.UnknownError(cause, 'OTLP metric exporter failed to initialize'),
    }).pipe(
        Effect.tapError((error) => Effect.logWarning('OTLP metric exporter failed to initialize', Cause.fail(error)).pipe(Effect.annotateLogs({ protocol }))),
        Effect.option,
    );
});

const createPrometheusReader = Effect.fnUntraced(function* (producer: MetricProducer) {
    const [loaded, host, port] = yield* Effect.all(
        [
            loadOptional(() => import('@opentelemetry/exporter-prometheus'), 'Prometheus metric exporter unavailable'),
            Config.schema(Schema.Trim.check(Schema.isNonEmpty()), 'OTEL_EXPORTER_PROMETHEUS_HOST').pipe(Effect.option),
            Config.option(Config.schema(Port, 'OTEL_EXPORTER_PROMETHEUS_PORT')).pipe(
                Effect.tapError((error) => Effect.logWarning('OTEL_EXPORTER_PROMETHEUS_PORT invalid, using default', Cause.fail(error))),
                Effect.orElseSucceed(Option.none<number>),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    return Option.map(loaded, ({ PrometheusExporter }) => {
        const exporter = new PrometheusExporter({
            ...Option.match(host, { onNone: () => ({}), onSome: (value) => ({ host: value }) }),
            ...Option.match(port, { onNone: () => ({}), onSome: (value) => ({ port: value }) }),
            metricProducers: [producer],
            preventServerStart: true,
        });
        const start = Effect.tryPromise({
            try: () => exporter.startServer(),
            catch: (cause) => new Cause.UnknownError(cause, 'Prometheus exporter server failed to start'),
        }).pipe(Effect.ignore({ log: 'Warn', message: 'Prometheus exporter server failed to start' }));
        return { reader: exporter, start };
    });
});

const buildReadersFromSdk = Effect.fnUntraced(function* (names: readonly string[], { ConsoleMetricExporter, PeriodicExportingMetricReader }: typeof SdkMetrics) {
    const hasPrometheus = Array.contains(names, 'prometheus');
    const hasConsole = Array.contains(names, 'console');
    const hasOtlp = Array.contains(names, 'otlp');
    const emptyResource = yield* Layer.build(Resource.layerEmpty);
    const [interval, timeout] = hasConsole || hasOtlp ? yield* Effect.all([readPositiveInt('OTEL_METRIC_EXPORT_INTERVAL', 60_000), readPositiveInt('OTEL_METRIC_EXPORT_TIMEOUT', 30_000)]) : [60_000, 30_000];
    const timing = { exportIntervalMillis: interval, exportTimeoutMillis: Math.min(timeout, interval) };
    const makeEffectProducer = (preference: OtelMetrics.TemporalityPreference) => OtelMetrics.makeProducer(preference).pipe(Effect.provide(emptyResource));
    const prometheus = hasPrometheus ? yield* createPrometheusReader(yield* makeEffectProducer('cumulative')) : Option.none();
    const consoleReader = hasConsole ? Option.some<IMetricReader>(new PeriodicExportingMetricReader({ exporter: new ConsoleMetricExporter(), metricProducers: [yield* makeEffectProducer('cumulative')], ...timing })) : Option.none();
    const otlpExporter = hasOtlp ? yield* createOtlpMetricExporter() : Option.none<PushMetricExporter>();
    const otlpReader = yield* Option.match(otlpExporter, {
        onNone: () => Effect.succeedNone,
        onSome: Effect.fnUntraced(function* (exporter) {
            const temporality: OtelMetrics.TemporalityPreference = yield* Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE').pipe(
                Effect.map((value): OtelMetrics.TemporalityPreference => (value === 'delta' || value === 'lowmemory' ? 'delta' : 'cumulative')),
                Effect.orElseSucceed(Function.constant<OtelMetrics.TemporalityPreference>('cumulative')),
            );
            return Option.some<IMetricReader>(new PeriodicExportingMetricReader({ exporter, metricProducers: [yield* makeEffectProducer(temporality)], ...timing }));
        }),
    });
    const readers = [...prometheus.pipe(Option.map(Struct.get('reader')), Option.toArray), ...Option.toArray(consoleReader), ...Option.toArray(otlpReader)];
    return { readers, start: Option.match(prometheus, { onNone: Function.constant(Effect.void), onSome: Struct.get('start') }) };
});

const buildMetricReaders = (names: readonly string[]) => {
    const emptyResult = { readers: Array.empty<IMetricReader>(), start: Effect.void };
    return Array.isReadonlyArrayEmpty(names)
        ? Effect.succeed(emptyResult)
        : loadOptional(() => import('@opentelemetry/sdk-metrics'), 'OpenTelemetry metric readers unavailable').pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeed(emptyResult), onSome: (sdkMetrics) => buildReadersFromSdk(names, sdkMetrics) })));
};

const readSignalExporters = Effect.fnUntraced(function* (variable: string, supported: ReadonlySet<string>): Effect.fn.Return<readonly string[]> {
    const values = yield* Config.Array(Token, variable).pipe(Effect.map(Array.filter(String.isNonEmpty)), Effect.orElseSucceed(Array.empty<string>));
    const [valid, unsupported] = Array.partition(Array.dedupe(values), (name) => (supported.has(name) ? Result.succeed(name) : Result.fail(name)));
    yield* Effect.logWarning(`${variable} contains unsupported exporter values`).pipe(Effect.annotateLogs({ variable, unsupported }), Effect.when(Effect.succeed(!Array.contains(values, 'none') && Array.isReadonlyArrayNonEmpty(unsupported))));
    return Array.contains(values, 'none') ? [] : valid;
});

const appendEffectProducer = (producers: readonly MetricProducerConfigModel[] | null | undefined, entry: MetricProducerConfigModel) => {
    const existing = producers ?? [];
    return existing.some((producer) => Predicate.isObject(producer) && 'effect' in producer) ? [...existing] : [...existing, entry];
};

const attachEffectProducers = (meterProvider: ConfigurationModel['meter_provider'] | null): void => {
    const readers = Predicate.isNotNullish(meterProvider) && globalThis.Array.isArray(meterProvider.readers) ? meterProvider.readers : [];
    readers.forEach((reader) => {
        Option.toArray(Option.fromNullishOr(reader.periodic)).forEach((target) => {
            const { exporter } = target;
            const preference = exporter.otlp_http?.temporality_preference ?? exporter.otlp_grpc?.temporality_preference ?? exporter['otlp_file/development']?.temporality_preference ?? exporter.console?.temporality_preference;
            Object.assign(target, { producers: appendEffectProducer(target.producers, { effect: preference === 'delta' || preference === 'low_memory' ? { temporality: 'delta' } : {} }) });
        });
        Option.toArray(Option.fromNullishOr(reader.pull)).forEach((target) => {
            Object.assign(target, { producers: appendEffectProducer(target.producers, { effect: {} }) });
        });
    });
};

const reportScopeFailure = (exit: Exit.Exit<unknown, unknown>): Effect.Effect<void> =>
    Exit.match(exit, {
        onSuccess: Function.constant(Effect.void),
        onFailure: (cause) => {
            const squashed = Cause.squash(cause);
            const resetFlag = Effect.sync(() => {
                Option.fromUndefinedOr(squashed)
                    .pipe(Option.filter(Predicate.isObject), Option.toArray)
                    .forEach((target) => {
                        Reflect.set(target, Runtime.errorReported, false);
                    });
            });
            return Effect.logError(cause).pipe(Effect.andThen(resetFlag), Effect.when(Effect.succeed(!Cause.hasInterruptsOnly(cause) && Runtime.getErrorReported(squashed))));
        },
    });

const resolveConfigDiagLevel = (logLevel: ConfigurationModel['log_level'], fallback: DiagLogLevel): DiagLogLevel =>
    Option.fromNullishOr(logLevel).pipe(
        Option.map((level) => {
            const base = level.replace(/[2-4]$/u, '');
            return Match.value(base).pipe(
                Match.when('trace', () => (level === 'trace' ? DiagLogLevel.ALL : DiagLogLevel.VERBOSE)),
                Match.when('fatal', () => DiagLogLevel.NONE),
                Match.orElse(() => diagLogLevelFromString(base) ?? fallback),
            );
        }),
        Option.getOrElse(Function.constant(fallback)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const envContextLayer = Layer.unwrap(
    Effect.sync(() => {
        const getter = new EnvironmentGetter();
        const spanContext = trace.getSpanContext(new W3CTraceContextPropagator().extract(ROOT_CONTEXT, undefined, getter));
        const spanLayer = spanContext === undefined ? Layer.empty : Layer.parentSpan(OtelTracer.makeExternalSpan(spanContext));
        const baggageHeader = getter.get(undefined, 'baggage');
        const baggage = baggageHeader === undefined ? undefined : HttpTraceContext.baggageFromHeader(baggageHeader);
        const baggageLayer = baggage !== undefined && baggage.size > 0 ? Layer.succeed(HttpTraceContext.CurrentBaggage, baggage) : Layer.empty;
        return Layer.merge(spanLayer, baggageLayer);
    }),
);

const activeSignalsLayer = Effect.fnUntraced(function* (metricsOption: NodeOptions['metrics']) {
    const [sdkTrace, sdkMetrics, sdkLogs] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-trace')), Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@opentelemetry/sdk-logs'))], { concurrency: 'unbounded' });
    const hasTraces = OtelRuntime.unwrapTracerProvider(trace.getTracerProvider()) instanceof sdkTrace.TracerProvider;
    const hasMetrics = metrics.getMeterProvider() instanceof sdkMetrics.MeterProvider;
    const loggerProvider = logs.getLoggerProvider();
    const activeLoggerProvider = loggerProvider instanceof sdkLogs.LoggerProvider ? loggerProvider : undefined;
    const logged = activeLoggerProvider === undefined ? Layer.empty : Layer.provide(OtelLogger.layer({}), Layer.succeed(OtelLogger.OtelLoggerProvider, activeLoggerProvider));
    const metered = hasMetrics && metricsOption !== false ? NodeMetrics.layer(metricsOption) : Layer.empty;
    return Layer.mergeAll(hasTraces ? OtelTracer.layerGlobal : Layer.empty, metered, logged);
});

const applyConfigResourceAttributes = (enabledConfig: ConfigurationModel, resource: NodeOptions['resource'], mergeResourceAttributes: typeof mergeResourceAttributesConfig): void => {
    attachEffectProducers(enabledConfig.meter_provider);
    const existing = new Set((mergeResourceAttributes(enabledConfig.resource?.attributes ?? undefined, enabledConfig.resource?.attributes_list) ?? []).filter(({ value }) => value !== null).map(Struct.get('name')));
    const candidates: Record.ReadonlyRecord<string, unknown> = {
        ...resource.attributes,
        [ATTR_SERVICE_NAME]: resource.serviceName,
        ...(resource.serviceVersion === undefined || resource.serviceVersion === '' ? undefined : { [ATTR_SERVICE_VERSION]: resource.serviceVersion }),
    };
    const additions = Record.collect(
        Record.filterMap(candidates, (raw, name) => (existing.has(name) ? Result.failVoid : Result.mapError(Schema.decodeUnknownResult(ConfigAttributeValue)(globalThis.Array.isArray(raw) ? raw.filter(Predicate.isNotNullish) : raw), Function.constVoid))),
        (name, value) => ({ name, value }),
    );
    Option.toArray(Array.isReadonlyArrayNonEmpty(additions) ? Option.some(additions) : Option.none()).forEach((extra) => {
        Object.assign(enabledConfig, { resource: { ...enabledConfig.resource, attributes: [...(enabledConfig.resource?.attributes ?? []), ...extra] } });
    });
};

const startFromConfigFile = Effect.fnUntraced(function* (configFile: string, options: NodeOptions, shutdownTimeout: Duration.Input) {
    const [local, diagLevel, loaded] = yield* Effect.all([Effect.context<never>(), readDiagLevel, loadOptional(() => Promise.all([import('@opentelemetry/sdk-node'), import('@opentelemetry/api-config'), import('@opentelemetry/sdk-config')]), 'OpenTelemetry SDK packages unavailable for config file')], {
        concurrency: 'unbounded',
    });
    return yield* Option.match(loaded, {
        onNone: () => Effect.succeed(Layer.empty),
        onSome: Effect.fnUntraced(function* ([{ startNodeSdk }, { config: otelConfig }, { mergeResourceAttributesConfig }]) {
            const emptyResource = yield* Layer.build(Resource.layerEmpty);
            const producerContext = Context.merge(local, emptyResource);
            const inspected: { customized: boolean; disabled: boolean; logLevel: ConfigurationModel['log_level'] } = { customized: false, disabled: false, logLevel: undefined };
            const componentProviderRegistries: NonNullable<StartSdkFromConfigOptions['componentProviderRegistries']> = [
                {
                    MetricProducer: {
                        effect: (_reg, props) => Effect.runSyncWith(producerContext)(OtelMetrics.makeProducer(props['temporality'] === 'delta' ? 'delta' : 'cumulative')),
                    },
                },
            ];
            const customizeConfig = (config: ConfigurationModel): void => {
                const disabled = config.disabled === true;
                inspected.customized = true;
                inspected.disabled = disabled;
                inspected.logLevel = config.log_level;
                Option.toArray(disabled ? Option.none() : Option.some(config)).forEach((enabledConfig) => applyConfigResourceAttributes(enabledConfig, options.resource, mergeResourceAttributesConfig));
            };
            const acquired = yield* acquireSdk({
                otelConfig,
                start: () => startNodeSdk({ componentProviderRegistries, customizeConfig }),
                diagLevel: () => resolveConfigDiagLevel(inspected.logLevel, diagLevel),
                shutdownTimeout,
            });
            return yield* Match.value({ disabled: inspected.disabled, customized: inspected.customized, started: acquired.started }).pipe(
                Match.when({ disabled: true }, () => Effect.succeed(Layer.empty)),
                Match.when({ customized: false }, () => Effect.logWarning('OpenTelemetry config file failed to load, SDK disabled').pipe(Effect.annotateLogs({ configFile }), Effect.as(Layer.empty))),
                Match.when({ started: false }, () => Effect.logWarning('OpenTelemetry SDK failed to initialize from config file').pipe(Effect.annotateLogs({ configFile }), Effect.as(Layer.empty))),
                Match.orElse(() => registerSdkInstrumentations(options.sdk?.instrumentations).pipe(Effect.andThen(activeSignalsLayer(options.metrics)))),
            );
        }),
    });
});

const shutdownMetricReaders = (readers: readonly IMetricReader[], timeout: Duration.Input) => Effect.forEach(readers, (reader) => shutdownNodeSdk(reader, Function.constVoid, timeout), { concurrency: 'unbounded', discard: true });

const launchEnvSdk = Effect.fnUntraced(function* (options: NodeOptions, namedMetrics: readonly string[], flags: { readonly hasTraces: boolean; readonly hasLogs: boolean }, shutdownTimeout: Duration.Input) {
    const { instrumentations, ...envSdkOverrides } = options.sdk ?? {};
    const [diagLevel, loaded] = yield* Effect.all([readDiagLevel, loadOptional(() => import('@opentelemetry/sdk-node'), 'OpenTelemetry Node SDK unavailable')], { concurrency: 'unbounded' });
    return yield* Option.match(loaded, {
        onNone: () => Effect.succeed(Layer.empty),
        onSome: Effect.fnUntraced(function* ({ startNodeSdk }) {
            const builtMetrics = envSdkOverrides.metricReaders === undefined ? yield* buildMetricReaders(namedMetrics) : { readers: Array.empty<IMetricReader>(), start: Effect.void };
            const buildAndStart = Effect.gen(function* () {
                const overrideLogLevel = envSdkOverrides.logLevel?.trim();
                const effectiveDiagLevel = overrideLogLevel === undefined || overrideLogLevel === '' ? diagLevel : (diagLogLevelFromString(overrideLogLevel) ?? diagLevel);
                const acquired = yield* acquireSdk({
                    start: () =>
                        startNodeSdk({
                            ...envSdkOverrides,
                            logLevel: DiagLogLevel[Math.min(effectiveDiagLevel, DiagLogLevel.WARN)] ?? 'WARN',
                            resourceAttributes: { ...Resource.configToAttributes(options.resource), ...envSdkOverrides.resourceAttributes },
                            ...(envSdkOverrides.metricReaders === undefined ? { metricReaders: builtMetrics.readers } : undefined),
                            ...(flags.hasTraces || envSdkOverrides.spanProcessors !== undefined ? undefined : { spanProcessors: [] }),
                            ...(flags.hasLogs || envSdkOverrides.logRecordProcessors !== undefined ? undefined : { logRecordProcessors: [] }),
                        }),
                    diagLevel: Function.constant(effectiveDiagLevel),
                    onMetricsStarted: builtMetrics.start,
                    shutdownTimeout,
                });
                return yield* acquired.started ? registerSdkInstrumentations(instrumentations).pipe(Effect.andThen(activeSignalsLayer(options.metrics))) : shutdownMetricReaders(builtMetrics.readers, shutdownTimeout).pipe(Effect.as(Layer.empty));
            });
            return yield* flags.hasTraces || flags.hasLogs || envSdkOverrides.metricReaders !== undefined || builtMetrics.readers.length > 0 ? buildAndStart : Effect.succeed(Layer.empty);
        }),
    });
});

const startFromEnv = Effect.fnUntraced(function* (options: NodeOptions, shutdownTimeout: Duration.Input) {
    const disabled = yield* Effect.isSuccess(Config.schema(Token, 'OTEL_SDK_DISABLED').pipe(Effect.filterOrFail(Equal.equals('true'))));
    const named = disabled
        ? { traces: Array.empty<string>(), metrics: Array.empty<string>(), logs: Array.empty<string>() }
        : yield* Effect.all({
              traces: readSignalExporters('OTEL_TRACES_EXPORTER', SUPPORTED_SIGNAL_EXPORTERS.traces),
              metrics: readSignalExporters('OTEL_METRICS_EXPORTER', SUPPORTED_SIGNAL_EXPORTERS.metrics),
              logs: readSignalExporters('OTEL_LOGS_EXPORTER', SUPPORTED_SIGNAL_EXPORTERS.logs),
          });
    const envSdkOverrides = options.sdk ?? {};
    const hasTraces = envSdkOverrides.spanProcessors === undefined ? Array.isReadonlyArrayNonEmpty(named.traces) : envSdkOverrides.spanProcessors.length > 0;
    const hasMetrics = envSdkOverrides.metricReaders === undefined ? Array.isReadonlyArrayNonEmpty(named.metrics) : envSdkOverrides.metricReaders.length > 0;
    const hasLogs = envSdkOverrides.logRecordProcessors === undefined ? Array.isReadonlyArrayNonEmpty(named.logs) : envSdkOverrides.logRecordProcessors.length > 0;
    return disabled || (!hasTraces && !hasMetrics && !hasLogs) ? Layer.empty : yield* launchEnvSdk(options, named.metrics, { hasTraces, hasLogs }, shutdownTimeout);
});

const nodeSdkLayer = Effect.fnUntraced(function* (options: NodeOptions) {
    const shutdownTimeout = options.shutdownTimeout ?? Duration.seconds(3);
    const configFile = getStringFromEnv('OTEL_CONFIG_FILE');
    return configFile === undefined ? yield* startFromEnv(options, shutdownTimeout) : yield* startFromConfigFile(configFile, options, shutdownTimeout);
}, Layer.unwrap);

const processHooksLayer = (path?: string) =>
    Effect.gen(function* () {
        const services = yield* Effect.context<never>();
        const report = { compact: true, excludeEnv: true, reportOnFatalError: true, reportOnUncaughtException: true, ...(path === undefined ? { filename: 'stderr' } : { directory: dirname(path), filename: `${parse(path).name}.report.json` }) };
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
        yield* Effect.addFinalizer(reportScopeFailure);
    }).pipe(Layer.effectDiscard);

const emitSystemLog = (record: ReturnType<typeof LogRecord.make>, serviceName: string, writeLine: (scope: string, severity: LogLevel.Severity, format: () => string) => void, entry: Logger.Options<unknown>, severity: LogLevel.Severity): void => {
    const formatted = record.log(entry);
    writeLine(formatted.scope ?? serviceName, severity, () => LogRecord.formatText(formatted));
};

const makeSystemLogger = (record: ReturnType<typeof LogRecord.make>, serviceName: string, writeLine: (scope: string, severity: LogLevel.Severity, format: () => string) => void) =>
    Logger.make((entry: Logger.Options<unknown>) => (entry.logLevel === 'All' || entry.logLevel === 'None' ? undefined : emitSystemLog(record, serviceName, writeLine, entry, entry.logLevel)));

const systemAndFilterLayer = Effect.fnUntraced(function* (record: ReturnType<typeof LogRecord.make>, serviceName: string, level: LogLevel.LogLevel, filter: Record.ReadonlyRecord<string, LogLevel.LogLevel>) {
    const service = yield* Effect.serviceOption(SystemLog);
    const write = yield* Option.match(service, {
        onNone: () => Effect.succeedNone,
        onSome: (sysLog) =>
            sysLog.open(serviceName).pipe(
                Effect.tapError((error) => Effect.logWarning('system log unavailable', Cause.fail(error))),
                Effect.option,
            ),
    });
    return Option.match(write, {
        onNone: () => LogFilter.layer({ level, scopes: filter }),
        onSome: (writeLine) => Layer.merge(Logger.layer([makeSystemLogger(record, serviceName, writeLine)], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace')).pipe(Layer.provideMerge(LogFilter.layer({ level, scopes: filter, enforceFloor: true }))),
    });
}, Layer.unwrap);

const layer = (options: NodeOptions): Layer.Layer<never> => {
    const { resource, file } = options;
    const level = options.level ?? References.MinimumLogLevel.defaultValue();
    const filter = options.filter ?? {};
    const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
    const json = Logger.map(record, Formatter.formatJson);
    const sinks: readonly Sink[] = options.sinks ?? (file === undefined ? [Logger.withConsoleError(json)] : [RotatingFile.toLogger(json, file.path, file.rotation), ...(process.stderr.isTTY ? [makeTtyMirror()] : [])]);
    return processHooksLayer(file?.path).pipe(Layer.provideMerge(systemAndFilterLayer(record, resource.serviceName, level, filter)), Layer.provideMerge(nodeSdkLayer(options)), Layer.provideMerge([LogRecord.layer(sinks), Layer.succeed(Logger.LogToStderr, true), envContextLayer]));
};

const layerFromConfig = Effect.fnUntraced(function* (options: Omit<NodeOptions, 'file'> & { readonly target: 'file' | 'stderr'; readonly file?: string | undefined; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined }): Effect.fn.Return<Layer.Layer<never>> {
    const { resource, target, level, filter, file, rotation, ...rest } = options;
    const results = yield* Effect.all(
        {
            level: readLogSetting('level', Config.schema(LogFilter.Level)),
            filter: readLogSetting('filter', Config.schema(LogFilter.Scopes)),
            target: readLogSetting('target', Config.schema(Target)),
            size: readLogSetting('size', Config.schema(RotatingFile.Size)),
            age: readLogSetting('age', Config.schema(RotatingFile.Age)),
            backups: readLogSetting('backups', Config.schema(RotatingFile.Backups)),
        },
        { mode: 'result' },
    );
    const resolvedRotation = {
        ...rotation,
        ...results.size.pipe(readOption, Option.match({ onNone: () => ({}), onSome: (size) => ({ size }) })),
        ...results.age.pipe(readOption, Option.match({ onNone: () => ({}), onSome: (age) => ({ age }) })),
        ...results.backups.pipe(readOption, Option.match({ onNone: () => ({}), onSome: (backups) => ({ backups }) })),
    };
    const resolvedTarget = results.target.pipe(readOption, Option.getOrElse(Function.constant(target)));
    const resolvedFile = resolvedTarget === 'stderr' ? undefined : { path: file ?? join(yield* resolveLogDirectory(resource.serviceName), `${resource.serviceName}.log`), rotation: resolvedRotation };
    const base = layer({
        ...rest,
        resource,
        level: level ?? results.level.pipe(readOption, Option.getOrElse(References.MinimumLogLevel.defaultValue)),
        filter: { ...filter, ...results.filter.pipe(readOption, Option.getOrElse(Record.empty<string, LogLevel.LogLevel>)) },
        ...(resolvedFile === undefined ? undefined : { file: resolvedFile }),
    });
    return Effect.forEach(
        Record.toEntries(Record.filterMap(results, (result) => (result._tag === 'Failure' ? Result.succeed(result.failure) : Result.failVoid))),
        Effect.fnUntraced(function* ([setting, error]) {
            const value = yield* Effect.option(Config.String(setting).pipe(Config.nested('log')));
            yield* Effect.annotateLogs(Effect.logWarning('setting value unrecognized, default kept', Cause.fail(error)), { variable: `log.${setting}`, ...Record.getSomes({ value }) });
        }),
        { discard: true },
    ).pipe(Effect.andThen(Effect.addFinalizer((exit) => (isInterrupted(exit) ? Effect.logInfo('process interrupted') : Effect.void))), Layer.effectDiscard, Layer.provideMerge(base));
}, Layer.unwrap);

const teardown: Runtime.Teardown = (exit, onExit) => (isInterrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit));

const NodeTelemetry = {
    layer,
    layerFromConfig,
    teardown,
    sdkLayer: NodeSdk.layer,
    prometheusHttp: PrometheusMetrics.layerHttp,
    formatPrometheus: PrometheusMetrics.format,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
