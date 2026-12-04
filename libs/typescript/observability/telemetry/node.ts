import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { layerGlobal, makeExternalSpan } from '@effect/opentelemetry/OtelTracer';
import { configToAttributes, layerEmpty } from '@effect/opentelemetry/Resource';
import { type DiagLogger, DiagLogLevel, diag, logs, ROOT_CONTEXT, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, getStringFromEnv, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, Effect, Exit, Formatter, flow, Layer, Logger, LogLevel, Match, Metric, Option, Predicate, Record, Ref, References, Runtime, Schema, SchemaGetter, Struct, UndefinedOr } from 'effect';
import envPaths from 'env-paths';
import { Logging } from '#/logging';
import { RotatingFile } from '#/rotating-file';
import { runtimeMetrics } from '#/runtime-metrics';
import { SystemLog } from '#/system-log';

// --- [TABLES] --------------------------------------------------------------------------

const SIGNALS = { traces: 'OTEL_TRACES_EXPORTER', metrics: 'OTEL_METRICS_EXPORTER', logs: 'OTEL_LOGS_EXPORTER' } as const;

const DIAGNOSTICS = { error: 'Error', warn: 'Warn', info: 'Info', debug: 'Debug', verbose: 'Trace' } as const satisfies Record<keyof DiagLogger, LogLevel.LogLevel>;
const metricExporters = {
    grpc: Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-grpc')),
    'http/json': Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-http')),
    'http/protobuf': Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-proto')),
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const exporters = Config.all({
    disabled: Config.Boolean('OTEL_SDK_DISABLED').pipe(Config.withDefault(false)),
    names: Config.all(Record.map(SIGNALS, (variable) => Config.Array(Schema.Trim, variable).pipe(Config.withDefault([])))),
}).pipe(Config.map(({ disabled, names }) => Record.map(names, (named) => (disabled || Array.contains(named, 'none') ? [] : named))));

const metricReading = Config.all({
    protocol: Config.Literals(Struct.keys(metricExporters), 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL').pipe(
        Config.orElse(() => Config.Literals(Struct.keys(metricExporters), 'OTEL_EXPORTER_OTLP_PROTOCOL')),
        Config.withDefault('http/protobuf'),
    ),
    timing: Config.all({ exportIntervalMillis: Config.option(Config.Int('OTEL_METRIC_EXPORT_INTERVAL')), exportTimeoutMillis: Config.option(Config.Int('OTEL_METRIC_EXPORT_TIMEOUT')) }),
});

const Level = Schema.Literals(['trace', 'debug', 'info', 'notice', 'warning', 'error', 'critical', 'warn', 'fatal']).transform(['Trace', 'Debug', 'Info', 'Info', 'Warn', 'Error', 'Fatal', 'Warn', 'Fatal']);
const Scope = Schema.String.pipe(Schema.decodeTo(Schema.Array(Schema.String), { decode: SchemaGetter.split({ separator: '=' }), encode: SchemaGetter.transform((entry) => entry.join('=')) }), Schema.decodeTo(Schema.Tuple([Schema.Trim, Schema.Trim.pipe(Schema.decodeTo(Level))])));
const Target = Schema.Literals(['file', 'stderr']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const interrupted = <A, E>(exit: Exit.Exit<A, E>) => Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause);
const propagator = new W3CTraceContextPropagator();
const toSystemLog = Effect.fnUntraced(function* (self: ReturnType<typeof Logging.record>, subsystem: string, log: SystemLog['Service']) {
    const write = yield* log.open(subsystem);
    return Logger.make((entry: Logger.Options<unknown>) => {
        if (entry.logLevel === 'All' || entry.logLevel === 'None') {
            return;
        }
        const record = self.log(entry);
        write(record.scope ?? subsystem, entry.logLevel, () => Logging.formatText(record));
    });
});
const stderrWarnings = Logger.make((entry: Logger.Options<unknown>) => (LogLevel.isGreaterThanOrEqualTo(entry.logLevel, 'Warn') ? Logger.defaultLogger.log(entry) : undefined));
const metricReader = Effect.gen(function* () {
    const { protocol, timing } = yield* metricReading;
    const { OTLPMetricExporter } = yield* metricExporters[protocol];
    const { PeriodicExportingMetricReader } = yield* Effect.promise(() => import('@opentelemetry/sdk-metrics'));
    const { makeProducer } = yield* Effect.promise(() => import('@effect/opentelemetry/OtelMetrics'));
    return new PeriodicExportingMetricReader({ exporter: new OTLPMetricExporter(), metricProducers: [yield* makeProducer()], ...Record.getSomes(timing) });
}).pipe(Effect.provide(layerEmpty));
const started = Effect.fnUntraced(function* (named: Config.Success<typeof exporters>, resource: Parameters<typeof configToAttributes>[0]) {
    const local = yield* Effect.context<never>();
    const { startNodeSdk } = yield* Effect.promise(() => import('@opentelemetry/sdk-node'));
    const diagnostics = Record.map(DIAGNOSTICS, (severity) => flow(Effect.logWithLevel(severity), Effect.runSyncWith(local)<void, never>));
    const level = diagLogLevelFromString(getStringFromEnv('OTEL_LOG_LEVEL')) ?? DiagLogLevel.WARN;
    const metrics = yield* Match.value(named.metrics).pipe(
        Match.when(Array.isReadonlyArrayEmpty, () => Effect.succeed({ metricReaders: [] })),
        Match.when(Array.contains('otlp'), () => Effect.map(metricReader, (reader) => ({ metricReaders: [reader] }))),
        Match.orElse(() => Effect.succeed({})),
    );
    const options = {
        ...UndefinedOr.match(DiagLogLevel[Math.min(level, DiagLogLevel.WARN)], { onUndefined: () => ({}), onDefined: (logLevel) => ({ logLevel }) }),
        resourceAttributes: configToAttributes(resource),
        ...metrics,
        ...(Array.isReadonlyArrayEmpty(named.traces) ? { spanProcessors: [] } : {}),
        ...(Array.isReadonlyArrayEmpty(named.logs) ? { logRecordProcessors: [] } : {}),
    };
    return yield* Effect.acquireRelease(Effect.sync(() => startNodeSdk(options)).pipe(Effect.tap(() => Effect.sync(() => diag.setLogger(diagnostics, { logLevel: level, suppressOverrideMessage: true })))), (sdk) =>
        Effect.promise(() => sdk.shutdown()).pipe(Effect.ignoreCause({ log: 'Warn', message: 'OpenTelemetry SDK shutdown failed' }), Effect.andThen(Effect.sync(() => diag.disable()))),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerFromEnvironment = Effect.sync(() => propagator.extract(ROOT_CONTEXT, undefined, new EnvironmentGetter())).pipe(
    Effect.map((context) => UndefinedOr.match(trace.getSpanContext(context), { onUndefined: () => Layer.empty, onDefined: flow(makeExternalSpan, Layer.parentSpan) })),
    Layer.unwrap,
);
const layerNodeSdk = Effect.fnUntraced(function* (resource: Parameters<typeof started>[1]) {
    const named = yield* exporters;
    const logged = Effect.all([Effect.promise(() => import('@opentelemetry/sdk-logs')), Effect.promise(() => import('@effect/opentelemetry/OtelLogger'))]).pipe(
        Effect.map(([{ LoggerProvider }, { layer, OtelLoggerProvider }]) => Option.match(Option.liftPredicate(logs.getLoggerProvider(), Schema.is(Schema.instanceOf(LoggerProvider))), { onNone: () => Layer.empty, onSome: (provider) => Layer.provide(layer({}), Layer.succeed(OtelLoggerProvider, provider)) })),
        Layer.unwrap,
    );
    const bridged = Layer.mergeAll(Array.isReadonlyArrayEmpty(named.traces) ? Layer.empty : layerGlobal, Array.isReadonlyArrayEmpty(named.metrics) ? Layer.empty : Metric.enableRuntimeMetricsLayer, logged);
    return Object.values(named).every(Array.isReadonlyArrayEmpty) ? Layer.empty : Layer.provide(bridged, Layer.effectDiscard(started(named, resource)));
}, Layer.unwrap);
const layerUncaughtExceptionMonitor = Effect.gen(function* () {
    const services = yield* Effect.context<never>();
    const crashed = (...[error, origin]: ProcessEventMap['uncaughtExceptionMonitor']) => Cause.die(error).pipe(Effect.logFatal, Effect.annotateLogs({ origin }), Effect.runSyncWith(services)<void, never>);
    yield* Effect.acquireRelease(
        Effect.sync(() => process.on('uncaughtExceptionMonitor', crashed)),
        () => Effect.sync(() => process.removeListener('uncaughtExceptionMonitor', crashed)),
    );
}).pipe(Layer.effectDiscard);
const layerErrorReported = Effect.addFinalizer((exit) =>
    Exit.isFailure(exit) && !interrupted(exit) ? Effect.logError(exit.cause).pipe(Effect.andThen(Effect.sync(() => Option.map(Option.liftPredicate(Cause.squash(exit.cause), Predicate.isObject), (error) => Object.assign(error, { [Runtime.errorReported]: false }))))) : Effect.void,
).pipe(Layer.effectDiscard);
const layerNode = ({ resource, level, filter, file }: { readonly resource: Parameters<typeof layerNodeSdk>[0]; readonly level: LogLevel.LogLevel; readonly filter: Parameters<typeof Logging.filter>[1]; readonly file?: readonly [path: string, rotation: RotatingFile] }) => {
    const record = Logging.record({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid } });
    const json = Logger.map(record, Formatter.formatJson);
    const report = {
        compact: true,
        excludeEnv: true,
        reportOnFatalError: true,
        reportOnUncaughtException: true,
        ...UndefinedOr.match(file, { onUndefined: () => ({ filename: 'stderr' }), onDefined: ([path]) => ({ directory: dirname(path), filename: `${parse(path).name}.report.json` }) }),
    };
    const system = Effect.serviceOption(SystemLog).pipe(
        Effect.flatMap(
            Option.match({
                onNone: () => Effect.succeed(Layer.empty),
                onSome: (log) =>
                    toSystemLog(record, resource.serviceName, log).pipe(
                        Effect.map((logger) => Layer.merge(Logger.layer([logger], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace'))),
                        Effect.catch((error) => Effect.as(Effect.logWarning('system log unavailable', error), Layer.empty)),
                    ),
            }),
        ),
        Layer.unwrap,
    );
    const reporting = Effect.acquireRelease(
        Effect.sync(() => {
            const before = Struct.pick(process.report, Struct.keys(report));
            Object.assign(process.report, report);
            return before;
        }),
        (before) => Effect.sync(() => Object.assign(process.report, before)),
    );
    return Layer.mergeAll(layerUncaughtExceptionMonitor, layerErrorReported, runtimeMetrics(), Layer.effectDiscard(reporting)).pipe(
        Layer.provideMerge(system),
        Layer.provideMerge(Logging.filter(level, filter, { enforceFloor: true })),
        Layer.provideMerge(layerNodeSdk(resource)),
        Layer.provideMerge([Logging.layer(file === undefined ? [Logger.withConsoleError(json)] : [file[1].toLogger(json, file[0]), ...(process.stderr.isTTY ? [stderrWarnings] : [])]), Layer.succeed(Logger.LogToStderr, true), layerFromEnvironment]),
    );
};
const layerNodeFromConfig = Effect.fnUntraced(function* ({ resource, target, level, file }: { readonly resource: Parameters<typeof layerNode>[0]['resource']; readonly target: typeof Target.Type; readonly level?: LogLevel.LogLevel; readonly file?: string }) {
    const refused = yield* Ref.make<readonly (readonly [setting: string, error: Config.ConfigError])[]>([]);
    const group = 'log';
    const read = <A>(setting: string, config: Config.Config<A>) => Effect.catch(config.pipe(Config.option, Config.nested(setting), Config.nested(group)), (error) => Effect.as(Ref.update(refused, Array.append([setting, error] as const)), Option.none<A>()));
    const stated = yield* Effect.all({
        level: read('level', Config.schema(Level)),
        filter: read('filter', Config.Array(Scope).pipe(Config.map(Record.fromEntries))),
        target: read('target', Config.schema(Target)),
        size: read('size', Config.schema(RotatingFile.fields.size)),
        age: read('age', Config.schema(RotatingFile.fields.age)),
        backups: read('backups', Config.schema(RotatingFile.fields.backups)),
    });
    const path = file ?? join(envPaths(resource.serviceName, { suffix: '' }).log, `${resource.serviceName}.log`);
    return Ref.get(refused).pipe(
        Effect.flatMap(
            Effect.forEach(([setting, error]) => Effect.flatMap(Effect.option(Config.String(setting).pipe(Config.nested(group))), (value) => Effect.annotateLogs(Effect.logWarning('setting value unrecognized, default kept', Cause.fail(error)), { variable: `${group}.${setting}`, ...Record.getSomes({ value }) })), {
                discard: true,
            }),
        ),
        Effect.andThen(Effect.addFinalizer((exit) => (interrupted(exit) ? Effect.logInfo('process interrupted') : Effect.void))),
        Layer.effectDiscard,
        Layer.provideMerge(
            layerNode({
                resource,
                level: level ?? Option.getOrElse(stated.level, () => 'Info' as const),
                filter: Option.getOrElse(stated.filter, Record.empty<string, LogLevel.LogLevel>),
                ...(Option.getOrElse(stated.target, () => target) === 'stderr' ? {} : { file: [path, RotatingFile.make(Record.getSomes(Struct.pick(stated, ['size', 'age', 'backups'])))] as const }),
            }),
        ),
    );
}, Layer.unwrap);
const teardown: Runtime.Teardown = (exit, onExit) => (interrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit));

// --- [EXPORTS] -------------------------------------------------------------------------

export { layerErrorReported, layerFromEnvironment, layerNode, layerNodeFromConfig, layerNodeSdk, layerUncaughtExceptionMonitor, teardown };
