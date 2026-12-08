import { OtelLogger, OtelMetrics, OtelTracer, Resource } from '@effect/opentelemetry';
import type { Instrumentation, InstrumentationDeps } from '@opentelemetry/browser-api';
import type { LogsConfig, RootConfig, TracesConfig } from '@opentelemetry/browser-sdk';
import type { LocationDocumentProviderConfig } from '@opentelemetry/browser-sdk/document';
import type { SessionIdGenerator, SessionStore } from '@opentelemetry/browser-sdk/session';
import { Array, Cause, Context, Duration, Effect, Function, Layer, Logger, Match, Metric, MutableRef, Option, Predicate, Record, Semaphore, String, Struct } from 'effect';
import { LogRecord } from '#/logs/record';
import { OtelRuntime } from '#/sdk/globals';

// --- [TYPES] ---------------------------------------------------------------------------

type LifecycleState = 'disabled' | 'starting' | 'enabled' | 'closed';

type InstrumentationConfigs = { readonly [K in keyof typeof INSTRUMENTATIONS]?: Parameters<(typeof INSTRUMENTATIONS)[K]['start']>[0] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLAIMS = { logs: Struct.pick(OtelRuntime.slots, ['logs']), traces: Struct.pick(OtelRuntime.slots, ['trace', 'propagation', 'context']) };

// --- [SERVICES] ------------------------------------------------------------------------

class BrowserTelemetry extends Context.Service<
    BrowserTelemetry,
    {
        readonly enable: Effect.Effect<void>;
        readonly disable: Effect.Effect<void>;
        readonly flush: Effect.Effect<void>;
        readonly sessionId: Effect.Effect<Option.Option<string>>;
    }
>()('@rasm/telemetry/sdk/browser/BrowserTelemetry') {
    static readonly layer = (
        options: Pick<RootConfig, 'setGlobals' | 'logLevel' | 'batchProcessorConfig'> &
            Partial<Parameters<typeof LogRecord.layer>[1]> & {
                readonly resource: Parameters<typeof Resource.configToAttributes>[0];
                readonly baseUrl?: string | undefined;
                readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
                readonly enabled?: boolean | undefined;
                readonly logs?: false | (NonNullable<RootConfig['exportConfig']> & Pick<LogsConfig, 'batchProcessorConfig' | 'logRecordLimits' | 'processors'>) | undefined;
                readonly traces?: false | (NonNullable<RootConfig['exportConfig']> & Pick<TracesConfig, 'batchProcessorConfig' | 'spanLimits' | 'processors' | 'sampler' | 'propagators' | 'contextManager'>) | undefined;
                readonly metrics?: false | (NonNullable<RootConfig['exportConfig']> & { readonly interval?: Duration.Input | undefined; readonly timeout?: Duration.Input | undefined; readonly temporality?: OtelMetrics.TemporalityPreference | undefined; readonly runtime?: boolean | undefined }) | undefined;
                readonly session?: false | { readonly maxDuration?: Duration.Input | undefined; readonly inactivityTimeout?: Duration.Input | undefined; readonly store?: SessionStore | undefined; readonly idGenerator?: SessionIdGenerator | undefined } | undefined;
                readonly document?: false | LocationDocumentProviderConfig | undefined;
                readonly instrumentations?: false | InstrumentationConfigs | undefined;
                readonly extraInstrumentations?: readonly Instrumentation[] | undefined;
                readonly flushTimeout?: Duration.Input | undefined;
                readonly shutdownTimeout?: Duration.Input | undefined;
            },
    ): Layer.Layer<BrowserTelemetry> =>
        Effect.gen(function* () {
            const configs = { logs: options.logs ?? {}, traces: options.traces ?? {}, metrics: options.metrics ?? {} };
            const base = Option.fromUndefinedOr(options.baseUrl).pipe(Option.flatMap(parseUrl));
            yield* Effect.logWarning('invalid browser OTLP baseUrl').pipe(Effect.annotateLogs({ baseUrl: options.baseUrl }), Effect.when(Effect.succeed(options.baseUrl !== undefined && Option.isNone(base))));
            const endpoints = yield* Effect.all(
                Record.map(configs, (config, signal) =>
                    Match.value(config).pipe(
                        Match.when(false, () => Effect.succeedNone),
                        Match.when({ url: Match.string }, ({ url }) => {
                            const parsed = parseUrl(url).pipe(Option.map(({ origin, pathname, search }) => `${origin}${pathname}${search}`));
                            return Effect.logWarning('invalid browser OTLP signal url').pipe(Effect.annotateLogs({ signal, url }), Effect.when(Effect.succeed(Option.isNone(parsed))), Effect.as(parsed));
                        }),
                        Match.orElse(() => Effect.succeed(base.pipe(Option.map(({ origin, pathname, search }) => `${origin}${pathname.replace(/\/+$/u, '')}/v1/${signal}${search}`)))),
                    ),
                ),
            );
            const logs = activeSignal(configs.logs, endpoints.logs);
            const traces = activeSignal(configs.traces, endpoints.traces);
            const metrics = activeSignal(configs.metrics, endpoints.metrics);
            return yield* Effect.gen(function* () {
                const signals = { logs: Option.isSome(logs), traces: Option.isSome(traces) };
                const state = MutableRef.make<LifecycleState>('disabled');
                const flushTimeout = options.flushTimeout ?? Duration.seconds(2);
                const shutdownTimeout = options.shutdownTimeout ?? Duration.seconds(3);
                const exportUrls = Array.dedupe(Array.getSomes(Record.values(endpoints)));
                const [{ browserDetector }, session, documents, instrumentations] = yield* Effect.all(
                    [
                        Effect.promise(() => import('@opentelemetry/browser-sdk/browser-detector')),
                        Effect.gen(function* () {
                            const config = Option.liftPredicate(options.session, (value) => value !== false).pipe(Option.getOrUndefined);
                            const { createDefaultSessionIdGenerator, createLocalStorageSessionStore, createSessionLogRecordProcessor, createSessionManager, createSessionSpanProcessor } = yield* Effect.promise(() => import('@opentelemetry/browser-sdk/session'));
                            const manager = createSessionManager({
                                sessionIdGenerator: config?.idGenerator ?? createDefaultSessionIdGenerator(),
                                sessionStore: config?.store ?? createLocalStorageSessionStore(),
                                ...Record.map(Record.getSomes({ maxDuration: durationIn(config?.maxDuration), inactivityTimeout: durationIn(config?.inactivityTimeout) }), Duration.toSeconds),
                            });
                            const provider = {
                                getSessionId: () =>
                                    Option.some(manager).pipe(
                                        Option.filter(() => MutableRef.get(state) === 'enabled'),
                                        Option.flatMapNullishOr((active) => active.getSessionId()),
                                        Option.getOrNull,
                                    ),
                            };
                            const pending = MutableRef.make(Option.none<Promise<void>>());
                            return {
                                start: Effect.tryPromise({
                                    try: () =>
                                        pending.pipe(
                                            MutableRef.get,
                                            Option.getOrElse(() => {
                                                const run = manager.start().finally(() => {
                                                    MutableRef.set(pending, Option.none());
                                                    Array.of(manager)
                                                        .filter(() => !Array.contains(['starting', 'enabled'], MutableRef.get(state)))
                                                        .forEach((stopped) => {
                                                            stopped.shutdown();
                                                        });
                                                });
                                                MutableRef.set(pending, Option.some(run));
                                                return run;
                                            }),
                                        ),
                                    catch: (cause) => new Cause.UnknownError(cause, 'browser session manager start failed'),
                                }).pipe(Effect.ignore({ log: 'Warn' }), Effect.interruptible, Effect.timeoutOption(flushTimeout)),
                                stop: Effect.sync(() => {
                                    manager.shutdown();
                                }),
                                sessionId: Effect.sync(() => Option.fromNullishOr(provider.getSessionId())),
                                processors: { logs: [createSessionLogRecordProcessor(provider)], traces: [createSessionSpanProcessor(provider)] },
                            };
                        }).pipe(Effect.when(Effect.succeed(options.session !== false && (signals.logs || signals.traces || options.session !== undefined)))),
                        Option.liftPredicate(options.document, (config) => config !== false).pipe(
                            Option.filter(() => signals.logs || signals.traces),
                            Option.map((config) =>
                                Effect.promise(() => import('@opentelemetry/browser-sdk/document')).pipe(
                                    Effect.map(({ createDocumentLogRecordProcessor, createDocumentSpanProcessor, createLocationDocumentProvider }) => {
                                        const provider = createLocationDocumentProvider(config);
                                        return { logs: [createDocumentLogRecordProcessor(provider)], traces: [createDocumentSpanProcessor(provider)] };
                                    }),
                                ),
                            ),
                            Effect.transposeOption,
                        ),
                        Effect.filterMapEffect(
                            Option.liftPredicate(options.instrumentations ?? {}, (settings) => settings !== false).pipe(
                                Option.toArray,
                                Array.flatMap((settings) =>
                                    Struct.keys(INSTRUMENTATIONS)
                                        .filter((key) => signals[INSTRUMENTATIONS[key].signal] && settings[key] !== false && (settings[key] !== undefined || INSTRUMENTATIONS[key].enabled))
                                        .map((key) => ({ key, config: settings[key] })),
                                ),
                            ),
                            <K extends keyof typeof INSTRUMENTATIONS>({ key, config }: { readonly key: K; readonly config: InstrumentationConfigs[K] }) => {
                                const rows: { readonly [P in keyof typeof INSTRUMENTATIONS]: { readonly signal: keyof typeof CLAIMS; readonly start: (config: InstrumentationConfigs[P], exportUrls: readonly string[]) => Effect.Effect<Instrumentation, Cause.UnknownError> } } = INSTRUMENTATIONS;
                                return rows[key].start(config, exportUrls).pipe(
                                    Effect.map((instance) => ({ signal: rows[key].signal, instance })),
                                    Effect.tapError(Effect.logWarning),
                                    Effect.annotateLogs({ instrumentation: key }),
                                    Effect.result,
                                );
                            },
                            { concurrency: 'unbounded' },
                        ),
                    ],
                    { concurrency: 'unbounded' },
                );
                const resource = { ...options.resource, attributes: { ...browserDetector.detect().attributes, ...options.resource.attributes } };
                const contexts = [...session.pipe(Option.map(Struct.get('processors')), Option.toArray), ...Option.toArray(documents)];
                const sdkConfig = <Processor, Config extends NonNullable<RootConfig['exportConfig']> & { readonly processors?: Processor[] | undefined }>(config: Config, url: Option.Option<string>, shared: readonly Processor[]) => ({
                    resourceAttributes: Resource.configToAttributes(resource),
                    ...Struct.pick(options, ['setGlobals', 'logLevel', 'batchProcessorConfig']),
                    ...Struct.omit(config, ['url', 'headers']),
                    processors: [...shared, ...(config.processors ?? [])],
                    ...url.pipe(
                        Option.map((target) => ({ url: target, headers: { ...options.headers, ...config.headers } })),
                        Option.bindTo('exportConfig'),
                        Option.getOrUndefined,
                    ),
                });
                const [loggerProvider, tracing] = yield* Effect.all(
                    [
                        logs.pipe(
                            Option.map((config) =>
                                Effect.gen(function* () {
                                    const [{ startLogsSdk }, { LoggerProvider }] = yield* Effect.promise(() => Promise.all([import('@opentelemetry/browser-sdk/logs'), import('@opentelemetry/sdk-logs')]));
                                    return yield* acquireSdk(
                                        'logs',
                                        () => {
                                            const sdk = startLogsSdk(sdkConfig(config, endpoints.logs, contexts.flatMap(Struct.get('logs'))));
                                            return { ...sdk, provider: Option.liftPredicate(sdk.loggerProvider, (provider) => provider instanceof LoggerProvider) };
                                        },
                                        shutdownTimeout,
                                    );
                                }),
                            ),
                            Effect.transposeOption,
                            Effect.map(Option.flatten),
                        ),
                        traces.pipe(
                            Option.map((config) =>
                                Effect.gen(function* () {
                                    const [{ startTracesSdk }, { TracerProvider }] = yield* Effect.promise(() => Promise.all([import('@opentelemetry/browser-sdk/traces'), import('@opentelemetry/sdk-trace')]));
                                    return yield* acquireSdk(
                                        'traces',
                                        () => {
                                            const sdk = startTracesSdk(sdkConfig(config, endpoints.traces, contexts.flatMap(Struct.get('traces'))));
                                            return { ...sdk, provider: Option.all({ tracerProvider: Option.liftPredicate(sdk.tracerProvider, (provider) => provider instanceof TracerProvider), propagator: Option.fromUndefinedOr(sdk.propagator) }) };
                                        },
                                        shutdownTimeout,
                                    );
                                }),
                            ),
                            Effect.transposeOption,
                            Effect.map(Option.flatten),
                        ),
                    ],
                    { concurrency: 'unbounded' },
                );
                const reader = yield* Option.all({ url: endpoints.metrics, config: metrics }).pipe(
                    Option.map(({ url, config }) =>
                        Effect.promise(() => Promise.all([import('@opentelemetry/sdk-metrics'), import('@opentelemetry/exporter-metrics-otlp-http')])).pipe(
                            Effect.map(([{ PeriodicExportingMetricReader }, { OTLPMetricExporter }]) => {
                                const interval = durationIn(config.interval);
                                const timeout = durationIn(config.timeout).pipe(Option.map(Duration.min(Option.getOrElse(interval, Function.constant(Duration.infinity)))));
                                return {
                                    config,
                                    reader: new PeriodicExportingMetricReader({
                                        exporter: new OTLPMetricExporter({ url, headers: { ...options.headers, ...config.headers } }),
                                        ...Record.map(Record.getSomes({ exportIntervalMillis: interval, exportTimeoutMillis: timeout }), Duration.toMillis),
                                    }),
                                };
                            }),
                        ),
                    ),
                    Effect.transposeOption,
                );
                const started = { logs: Option.isSome(loggerProvider), traces: Option.isSome(tracing) };
                const enabled = [...instrumentations.filter(({ signal }) => started[signal]).map(Struct.get('instance')), ...(options.extraInstrumentations ?? []).filter(() => started.logs || started.traces)];
                const deps: InstrumentationDeps = { ...Option.getOrUndefined(tracing), ...loggerProvider.pipe(Option.bindTo('loggerProvider'), Option.getOrUndefined) };
                const flushTargets = [...Option.toArray(loggerProvider), ...tracing.pipe(Option.map(Struct.get('tracerProvider')), Option.toArray), ...reader.pipe(Option.map(Struct.get('reader')), Option.toArray)];
                const gate = yield* Semaphore.make(1);
                const toggle = (run: (target: Instrumentation) => void, message: string) =>
                    Effect.forEach(
                        enabled,
                        (target) =>
                            Effect.try({
                                try: () => {
                                    run(target);
                                },
                                catch: (cause) => new Cause.UnknownError(cause, message),
                            }).pipe(Effect.annotateLogs({ instrumentation: target.instrumentationName }), Effect.ignore({ log: 'Warn' })),
                        { discard: true },
                    );
                const stop = Effect.fnUntraced(
                    function* (next: Exclude<LifecycleState, 'starting' | 'enabled'>) {
                        const previous = MutableRef.getAndSet(state, next);
                        yield* toggle((target) => target.disable(), 'browser instrumentation disable failed').pipe(Effect.andThen(session.pipe(Option.map(Struct.get('stop')), Effect.transposeOption)), Effect.when(Effect.succeed(previous === 'enabled')));
                    },
                    Effect.when(Effect.sync(() => MutableRef.get(state) !== 'closed')),
                    Effect.uninterruptible,
                    gate.withPermit,
                    Effect.asVoid,
                );
                const service = {
                    enable: Effect.gen(function* () {
                        MutableRef.set(state, 'starting');
                        yield* session.pipe(Option.map(Struct.get('start')), Effect.transposeOption);
                        MutableRef.set(state, 'enabled');
                        yield* toggle((target) => target.enable(deps), 'browser instrumentation enable failed');
                    }).pipe(Effect.when(Effect.sync(() => MutableRef.get(state) === 'disabled')), Effect.uninterruptible, gate.withPermit, Effect.asVoid),
                    disable: stop('disabled'),
                    flush: Effect.forEach(flushTargets, (target) => Effect.tryPromise({ try: () => target.forceFlush(), catch: (cause) => new Cause.UnknownError(cause, 'browser telemetry flush failed') }).pipe(Effect.ignore), { concurrency: 'unbounded', discard: true }).pipe(
                        Effect.timeoutOption(flushTimeout),
                        Effect.when(Effect.sync(() => MutableRef.get(state) !== 'closed')),
                        Effect.asVoid,
                    ),
                    sessionId: session.pipe(Option.map(Struct.get('sessionId')), Option.getOrElse(Function.constant(Effect.succeedNone))),
                };
                yield* Effect.addFinalizer(() => stop('closed'));
                yield* service.enable.pipe(Effect.when(Effect.succeed(options.enabled !== false)));
                yield* Effect.gen(function* () {
                    const run = Effect.runForkWith(yield* Effect.context<never>());
                    const signal = yield* Effect.abortSignal;
                    document.addEventListener(
                        'visibilitychange',
                        () => {
                            run(service.flush.pipe(Effect.when(Effect.succeed(document.visibilityState === 'hidden'))), { signal });
                        },
                        { signal },
                    );
                }).pipe(Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(flushTargets))));
                return Layer.mergeAll(
                    Layer.succeed(BrowserTelemetry, service),
                    ...tracing.pipe(
                        Option.map(({ tracerProvider }) => Layer.provide(OtelTracer.layer, Layer.succeed(OtelTracer.OtelTracerProvider, tracerProvider))),
                        Option.toArray,
                    ),
                    ...loggerProvider.pipe(
                        Option.map((provider) => Layer.provide(OtelLogger.layer({}), Layer.succeed(OtelLogger.OtelLoggerProvider, provider))),
                        Option.toArray,
                    ),
                    ...reader.pipe(
                        Option.map((current) => Layer.provide(OtelMetrics.layer(Function.constant(current.reader), { temporality: current.config.temporality, shutdownTimeout }), Resource.layer(resource))),
                        Option.toArray,
                    ),
                    ...reader.pipe(
                        Option.filter(({ config }) => config.runtime !== false),
                        Option.as(Metric.enableRuntimeMetricsLayer),
                        Option.toArray,
                    ),
                );
            }).pipe(Effect.when(Effect.succeed(Option.isSome(logs) || Option.isSome(traces) || Option.isSome(metrics))));
        }).pipe(
            Effect.when(Effect.sync(() => Predicate.hasProperty(globalThis, 'document'))),
            Effect.map(
                Function.flow(
                    Option.flatten,
                    Option.getOrElse(() => Layer.succeed(BrowserTelemetry, { enable: Effect.void, disable: Effect.void, flush: Effect.void, sessionId: Effect.succeedNone })),
                ),
            ),
            Layer.unwrap,
            (exporters) => LogRecord.layer(exporters, { ...options, sinks: options.sinks ?? [Logger.consolePrettyBrowser()] }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const durationIn = (input: Duration.Input | undefined) =>
    Option.fromUndefinedOr(input).pipe(
        Option.flatMap(Duration.fromInput),
        Option.filter((duration) => Duration.isFinite(duration) && Duration.isPositive(duration)),
    );

const parseUrl = (raw: string) =>
    Option.liftPredicate(raw.trim(), String.isNonEmpty).pipe(
        Option.flatMapNullishOr((url) => URL.parse(url, document.baseURI)),
        Option.filter(({ protocol }) => protocol === 'http:' || protocol === 'https:'),
    );

const activeSignal = <Config extends { readonly url?: string | undefined; readonly processors?: readonly unknown[] | undefined }>(config: false | Config, url: Option.Option<string>) =>
    Option.liftPredicate(config, (value) => value !== false).pipe(Option.filter((value) => Option.isSome(url) || Array.isReadonlyArrayNonEmpty(value.processors ?? [])));

const ignoreExportUrls = <Config extends { ignoreUrls?: (string | RegExp)[] }>(config: Config | undefined, exportUrls: readonly string[]) => ({ ...config, ignoreUrls: [...exportUrls, ...(config?.ignoreUrls ?? [])] });

const instrumentation = <Module, Config extends object>(row: {
    readonly signal: keyof typeof CLAIMS;
    readonly enabled: boolean;
    readonly load: () => Promise<Module>;
    readonly pick: (module: Module) => new (config?: Config) => Instrumentation;
    readonly configure?: (config: NoInfer<Config> | undefined, exportUrls: readonly string[]) => NoInfer<Config>;
}) => ({
    ...Struct.pick(row, ['signal', 'enabled']),
    start: (config: boolean | Config | undefined, exportUrls: readonly string[]) =>
        Effect.tryPromise({ try: row.load, catch: (cause) => new Cause.UnknownError(cause, 'browser instrumentation failed to load') }).pipe(
            Effect.map((module) => {
                const settings = Option.liftPredicate(config, (value): value is Config => Predicate.isObject(value)).pipe(Option.getOrUndefined);
                return new (row.pick(module))(row.configure?.(settings, exportUrls) ?? settings);
            }),
        ),
});

const INSTRUMENTATIONS = {
    webVitals: instrumentation({ signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/web-vitals'), pick: Struct.get('WebVitalsInstrumentation') }),
    errors: instrumentation({ signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/errors'), pick: Struct.get('ErrorsInstrumentation') }),
    fetch: instrumentation({ signal: 'traces', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/fetch'), pick: Struct.get('FetchInstrumentation'), configure: ignoreExportUrls }),
    xhr: instrumentation({ signal: 'traces', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/xhr'), pick: Struct.get('XhrInstrumentation'), configure: ignoreExportUrls }),
    documentLoad: instrumentation({ signal: 'traces', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/document-load'), pick: Struct.get('DocumentLoadInstrumentation') }),
    navigation: instrumentation({ signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/navigation'), pick: Struct.get('NavigationInstrumentation') }),
    navigationTiming: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/navigation-timing'), pick: Struct.get('NavigationTimingInstrumentation') }),
    resourceTiming: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/resource-timing'), pick: Struct.get('ResourceTimingInstrumentation'), configure: ignoreExportUrls }),
    elementTiming: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/element-timing'), pick: Struct.get('ElementTimingInstrumentation') }),
    userAction: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/user-action'), pick: Struct.get('UserActionInstrumentation') }),
    longAnimationFrame: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/long-animation-frame'), pick: Struct.get('LongAnimationFrameInstrumentation') }),
    console: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/console'), pick: Struct.get('ConsoleInstrumentation') }),
};

const acquireSdk = <Provider>(signal: keyof typeof CLAIMS, start: () => { readonly shutdown: () => Promise<void>; readonly provider: Option.Option<Provider> }, shutdownTimeout: Duration.Input) =>
    Effect.acquireRelease(
        Effect.gen(function* () {
            const { sdk, release } = OtelRuntime.claim(CLAIMS[signal], start);
            const stop = OtelRuntime.shutdown(sdk, shutdownTimeout, `browser ${signal} telemetry`).pipe(Effect.ensuring(Effect.sync(release)));
            yield* Effect.logWarning(`browser ${signal} SDK started no provider, ${signal} export disabled`).pipe(Effect.andThen(stop), Effect.when(Effect.succeed(Option.isNone(sdk.provider))));
            return { provider: sdk.provider, stop: stop.pipe(Effect.when(Effect.succeed(Option.isSome(sdk.provider)))) };
        }),
        Struct.get('stop'),
    ).pipe(Effect.map(Struct.get('provider')));

// --- [EXPORTS] -------------------------------------------------------------------------

export { BrowserTelemetry };
