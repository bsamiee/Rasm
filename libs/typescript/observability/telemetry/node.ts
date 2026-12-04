import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { layerGlobal, makeExternalSpan } from '@effect/opentelemetry/OtelTracer';
import { configToAttributes, layerEmpty } from '@effect/opentelemetry/Resource';
import { type DiagLogger, DiagLogLevel, diag, logs, ROOT_CONTEXT, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { PushMetricExporter } from '@opentelemetry/sdk-metrics';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, Effect, Equal, Exit, Formatter, Function, flow, Layer, Logger, LogLevel, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import envPaths from 'env-paths';
import { Logging } from '#/logging';
import { NodeMetrics } from '#/node-metrics';
import { RotatingFile } from '#/rotating-file';
import { SystemLog } from '#/system-log';

// --- [TABLES] --------------------------------------------------------------------------

const DEFAULT_METRIC_EXPORTER = Effect.promise((): Promise<PushMetricExporter> => import('@opentelemetry/exporter-metrics-otlp-proto').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()));
const METRIC_EXPORTERS: Record.ReadonlyRecord<string, Effect.Effect<PushMetricExporter>> = {
    grpc: Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-grpc').then(({ OTLPMetricExporter }) => new OTLPMetricExporter())),
    'http/json': Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-http').then(({ OTLPMetricExporter }) => new OTLPMetricExporter())),
    'http/protobuf': DEFAULT_METRIC_EXPORTER,
};

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const NonEmptyToken = Token.check(Schema.isNonEmpty());
const PositiveInt = Schema.Trim.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))));
const Level = Token.pipe(Schema.decodeTo(Schema.Literals(['trace', 'debug', 'info', 'notice', 'warning', 'error', 'critical', 'warn', 'fatal']).transform(['Trace', 'Debug', 'Info', 'Info', 'Warn', 'Error', 'Fatal', 'Warn', 'Fatal'])));
const Scope = Schema.String.pipe(Schema.decodeTo(Schema.Array(Schema.String), { decode: SchemaGetter.split({ separator: '=' }), encode: SchemaGetter.transform((entry) => entry.join('=')) }), Schema.decodeTo(Schema.Tuple([Schema.Trim.check(Schema.isNonEmpty()), Level])));
const Target = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));

const readDiagLevel = Config.schema(NonEmptyToken, 'OTEL_LOG_LEVEL').pipe(Effect.map(diagLogLevelFromString), Effect.filterOrFail(Predicate.isNotUndefined), Effect.orElseSucceed(Function.constant(DiagLogLevel.WARN)));
const readMetricExporter = Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL').pipe(
    Config.orElse(Function.constant(Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_PROTOCOL'))),
    Effect.map((value) => METRIC_EXPORTERS[value] ?? DEFAULT_METRIC_EXPORTER),
    Effect.orElseSucceed(Function.constant(DEFAULT_METRIC_EXPORTER)),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInterrupted = <A, E>(exit: Exit.Exit<A, E>) => Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause);
const readPositiveInt = (variable: string, fallback: number) => Config.schema(PositiveInt, variable).pipe(Effect.orElseSucceed(Function.constant(fallback)));
const readLogSetting = <A>(setting: string, config: Config.Config<A>) => config.pipe(Config.option, Config.nested(setting), Config.nested('log'));
const readOption = <A>(result: Result.Result<Option.Option<A>, Config.ConfigError>): Option.Option<A> => Result.getOrElse(result, Option.none);
const shutdownSdk = (sdk: { readonly shutdown: () => Promise<void> }) => Effect.promise(() => sdk.shutdown()).pipe(Effect.ignoreCause({ log: 'Warn', message: 'OpenTelemetry SDK shutdown failed' }), Effect.andThen(Effect.sync(() => diag.disable())));
const makeSystemLogger = (self: ReturnType<typeof Logging.record>, subsystem: string, write: Effect.Success<ReturnType<SystemLog['Service']['open']>>) =>
    Logger.make((entry: Logger.Options<unknown>) => {
        if (entry.logLevel !== 'All' && entry.logLevel !== 'None') {
            const record = self.log(entry);
            write(record.scope ?? subsystem, entry.logLevel, () => Logging.formatText(record));
        }
    });
const buildMetricReaders = Effect.fnUntraced(function* (names: readonly string[], timing: { readonly exportIntervalMillis: number; readonly exportTimeoutMillis: number }) {
    const targets = Array.dedupe(names.filter((name) => name === 'otlp' || name === 'console'));
    if (Array.isReadonlyArrayEmpty(names) || Array.isReadonlyArrayEmpty(targets)) {
        return Array.isReadonlyArrayEmpty(names) ? { metricReaders: [] } : {};
    }
    const [{ ConsoleMetricExporter, PeriodicExportingMetricReader }, { makeProducer }, otlpExporter] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@effect/opentelemetry/OtelMetrics')), readMetricExporter], { concurrency: 'unbounded' });
    const metricReaders = [];
    for (const target of targets) {
        metricReaders.push(new PeriodicExportingMetricReader({ exporter: target === 'console' ? new ConsoleMetricExporter() : yield* otlpExporter, metricProducers: [yield* makeProducer().pipe(Effect.provide(layerEmpty))], ...timing }));
    }
    return { metricReaders };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const envParentSpanLayer = Layer.unwrap(Effect.sync(() => Option.match(Option.fromUndefinedOr(trace.getSpanContext(new W3CTraceContextPropagator().extract(ROOT_CONTEXT, undefined, new EnvironmentGetter()))), { onNone: Function.constant(Layer.empty), onSome: flow(makeExternalSpan, Layer.parentSpan) })));
const nodeSdkLayer = Effect.fnUntraced(function* (resource: Parameters<typeof configToAttributes>[0]) {
    if (yield* Effect.isSuccess(Config.schema(Token, 'OTEL_SDK_DISABLED').pipe(Effect.filterOrFail(Equal.equals('true'))))) {
        return Layer.empty;
    }
    const raw = yield* Effect.all(Record.map({ traces: 'OTEL_TRACES_EXPORTER', metrics: 'OTEL_METRICS_EXPORTER', logs: 'OTEL_LOGS_EXPORTER' }, (variable) => Config.Array(Token, variable).pipe(Effect.map(Array.filter(String.isNonEmpty)), Effect.orElseSucceed(Array.empty<string>))));
    const named = Record.map(raw, (values) => (Array.contains(values, 'none') ? [] : values));
    const enabled = Record.map(named, Array.isReadonlyArrayNonEmpty);
    if (!enabled.traces && !enabled.metrics && !enabled.logs) {
        return Layer.empty;
    }
    const [interval, timeout] = yield* Effect.all([readPositiveInt('OTEL_METRIC_EXPORT_INTERVAL', 60_000), readPositiveInt('OTEL_METRIC_EXPORT_TIMEOUT', 30_000)]);
    const timing = { exportIntervalMillis: interval, exportTimeoutMillis: Math.min(timeout, interval) };
    const [local, level, { startNodeSdk }, metrics] = yield* Effect.all([Effect.context<never>(), readDiagLevel, Effect.promise(() => import('@opentelemetry/sdk-node')), buildMetricReaders(named.metrics, timing)], { concurrency: 'unbounded' });
    const diagnostics = Record.map({ error: 'Error', warn: 'Warn', info: 'Info', debug: 'Debug', verbose: 'Trace' } as const satisfies Record<keyof DiagLogger, LogLevel.LogLevel>, (severity) => flow(Effect.logWithLevel(severity), Effect.runSyncWith(local)<void, never>));
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            const sdk = startNodeSdk({ logLevel: DiagLogLevel[Math.min(level, DiagLogLevel.WARN)] ?? 'WARN', resourceAttributes: configToAttributes(resource), ...metrics, ...(enabled.traces ? undefined : { spanProcessors: [] }), ...(enabled.logs ? undefined : { logRecordProcessors: [] }) });
            diag.setLogger(diagnostics, { logLevel: level, suppressOverrideMessage: true });
            return sdk;
        }),
        shutdownSdk,
    );
    const [sdkLogs, otelLogger] = enabled.logs ? yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-logs')), Effect.promise(() => import('@effect/opentelemetry/OtelLogger'))], { concurrency: 'unbounded' }) : [];
    const provider = logs.getLoggerProvider();
    const logged = sdkLogs !== undefined && otelLogger !== undefined && provider instanceof sdkLogs.LoggerProvider ? Layer.provide(otelLogger.layer({}), Layer.succeed(otelLogger.OtelLoggerProvider, provider)) : Layer.empty;
    return Layer.mergeAll(enabled.traces ? layerGlobal : Layer.empty, enabled.metrics ? NodeMetrics.layer() : Layer.empty, logged);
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
        yield* Effect.addFinalizer(
            Effect.fnUntraced(function* (exit) {
                if (Exit.isFailure(exit) && !isInterrupted(exit)) {
                    yield* Effect.logError(exit.cause);
                    const squashed = Cause.squash(exit.cause);
                    if (Predicate.isObject(squashed)) {
                        Object.assign(squashed, { [Runtime.errorReported]: false });
                    }
                }
            }),
        );
    }).pipe(Layer.effectDiscard);
const systemAndFilterLayer = Effect.fnUntraced(function* (record: ReturnType<typeof Logging.record>, serviceName: string, level: LogLevel.LogLevel, filter: Parameters<typeof Logging.filter>[1]) {
    const service = yield* Effect.serviceOption(SystemLog);
    const write = Option.isSome(service) ? yield* Effect.option(Effect.tapError(service.value.open(serviceName), (error) => Effect.logWarning('system log unavailable', error))) : Option.none();
    return Option.isSome(write) ? Layer.merge(Logger.layer([makeSystemLogger(record, serviceName, write.value)], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace')).pipe(Layer.provideMerge(Logging.filter(level, filter, { enforceFloor: true }))) : Logging.filter(level, filter);
}, Layer.unwrap);

const layer = ({ resource, level, filter, file }: { readonly resource: Parameters<typeof configToAttributes>[0]; readonly level: LogLevel.LogLevel; readonly filter: Parameters<typeof Logging.filter>[1]; readonly file?: readonly [path: string, rotation: RotatingFile] | undefined }) => {
    const record = Logging.record({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
    const json = Logger.map(record, Formatter.formatJson);
    const sinks = file === undefined ? [Logger.withConsoleError(json)] : [file[1].toLogger(json, file[0]), ...(process.stderr.isTTY ? [Logger.make((entry: Logger.Options<unknown>) => (LogLevel.isGreaterThanOrEqualTo(entry.logLevel, 'Warn') ? Logger.defaultLogger.log(entry) : undefined))] : [])];
    return processHooksLayer(file?.[0]).pipe(Layer.provideMerge(systemAndFilterLayer(record, resource.serviceName, level, filter)), Layer.provideMerge(nodeSdkLayer(resource)), Layer.provideMerge([Logging.layer(sinks), Layer.succeed(Logger.LogToStderr, true), envParentSpanLayer]));
};
const layerFromConfig = Effect.fnUntraced(function* ({ resource, target, level, file }: { readonly resource: Parameters<typeof configToAttributes>[0]; readonly target: typeof Target.Type; readonly level?: LogLevel.LogLevel | undefined; readonly file?: string | undefined }) {
    const results = yield* Effect.all(
        {
            level: readLogSetting('level', Config.schema(Level)),
            filter: readLogSetting('filter', Config.Array(Scope).pipe(Config.map(Record.fromEntries))),
            target: readLogSetting('target', Config.schema(Target)),
            size: readLogSetting('size', Config.schema(RotatingFile.Size)),
            age: readLogSetting('age', Config.schema(RotatingFile.Age)),
            backups: readLogSetting('backups', Config.schema(RotatingFile.Backups)),
        },
        { mode: 'result' },
    );
    const rotation = {
        ...readOption(results.size).pipe(
            Option.map((size) => ({ size })),
            Option.getOrUndefined,
        ),
        ...readOption(results.age).pipe(
            Option.map((age) => ({ age })),
            Option.getOrUndefined,
        ),
        ...readOption(results.backups).pipe(
            Option.map((backups) => ({ backups })),
            Option.getOrUndefined,
        ),
    };
    const base = layer({
        resource,
        level: level ?? Option.getOrElse(readOption(results.level), References.MinimumLogLevel.defaultValue),
        filter: Option.getOrElse(readOption(results.filter), Record.empty<string, LogLevel.LogLevel>),
        ...(Option.getOrElse(readOption(results.target), Function.constant(target)) === 'stderr' ? undefined : { file: [file ?? join(envPaths(resource.serviceName, { suffix: '' }).log, `${resource.serviceName}.log`), RotatingFile.make(rotation)] as const }),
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

const NodeTelemetry = { layer, layerFromConfig, teardown } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
