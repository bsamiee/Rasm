import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { ATTR_SERVICE_INSTANCE_ID } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { runtimeMetrics } from '@rasm/metrics/runtime.node';
import { Array, Cause, Config, ConfigProvider, Duration, Effect, Exit, Formatter, Function, Layer, Logger, LogLevel, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaTransformation, String, Struct } from 'effect';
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
    readonly file?: { readonly path?: string | undefined; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined } | undefined;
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

const setting = <A>(config: Config.Config<A>) => config.pipe(Config.option, Config.nested('log'));
const chosen = <A>(result: Result.Result<Option.Option<A>, Config.ConfigError>) => result.pipe(Result.getSuccess, Option.flatten, Option.getOrUndefined);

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

const NodeTelemetry = {
    layer: Effect.fnUntraced(function* ({ resource, file, exporters, metrics, shutdownTimeout = 500, ...options }: NodeOptions): Effect.fn.Return<Layer.Layer<never>> {
        const { serviceName } = resource;
        const settings = yield* Effect.all(
            {
                level: setting(Config.schema(Level, 'level')),
                filter: setting(Config.Record(Schema.String, Level, 'filter', { trim: true })),
                target: setting(Config.schema(LogTarget, 'target')),
                size: setting(Config.schema(RotatingFile.Size, 'size')),
                age: setting(Config.schema(RotatingFile.Age, 'age')),
                backups: setting(Config.schema(RotatingFile.Backups, 'backups')),
            },
            { mode: 'result' },
        );
        const target = chosen(settings.target);
        const isConsole = (target ?? (file === undefined ? 'stderr' : 'file')) === 'stderr';
        const path = !isConsole && (target === 'file' || !(yield* isExported('LOGS'))) ? Option.some(file?.path ?? join(yield* logDirectory(serviceName), `${serviceName}.log`)) : Option.none();
        const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
        const json = Logger.map(record, Formatter.formatJson);
        const rotation = { ...file?.rotation, ...Record.filter({ size: chosen(settings.size), age: chosen(settings.age), backups: chosen(settings.backups) }, Predicate.isNotUndefined) };
        const pretty = Logger.consolePrettyTty();
        const terminal = process.stderr.isTTY
            ? [
                  Logger.make((entry: Logger.Options<unknown>) => {
                      Array.liftPredicate(({ logLevel }: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn'))(entry).forEach(pretty.log);
                  }),
              ]
            : [];
        const logs = {
            level: options.level ?? chosen(settings.level),
            filter: { ...options.filter, ...chosen(settings.filter) },
            sinks: options.sinks ?? (isConsole ? [Logger.withConsoleError(json)] : [...Option.toArray(path).map((at) => RotatingFile.toLogger(json, at, rotation).pipe(Effect.provide(layer))), ...terminal]),
        };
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
            yield* Effect.forEach(
                Record.toEntries(Record.filterMap(settings, (result: Result.Result<unknown, Config.ConfigError>) => Result.flip(result))),
                Effect.fnUntraced(function* ([name, error]) {
                    const value = yield* Effect.option(Config.String(name).pipe(Config.nested('log')));
                    yield* Effect.annotateLogs(Effect.logWarning('setting value unrecognized, default kept', Cause.fail(error)), { variable: `log.${name}`, ...Record.getSomes({ value }) });
                }),
                { discard: true },
            );
        });
        const systemLog = Effect.serviceOption(SystemLog).pipe(
            Effect.flatMap(Option.match({ onNone: () => Effect.succeedNone, onSome: (log) => log.open(serviceName).pipe(Effect.asSome) })),
            Effect.map(
                Option.match({
                    onNone: () => Layer.empty,
                    onSome: (writeLine) => {
                        const sink = Logger.make((entry: Logger.Options<unknown>) => {
                            const formatted = record.log(entry);
                            writeLine(formatted.scope ?? serviceName, entry.logLevel, () => LogRecord.formatText(formatted));
                        });
                        return Layer.merge(Logger.layer([sink], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace'));
                    },
                }),
            ),
            Effect.catch((error) => Effect.logWarning('system log unavailable', Cause.fail(error)).pipe(Effect.as(Layer.empty))),
        );
        return Layer.effectDiscard(crashReports).pipe(
            Layer.provideMerge(Layer.unwrap(systemLog)),
            Layer.provideMerge(
                exporters === undefined
                    ? OtlpTelemetry.layer({ resource: { ...resource, attributes: { [ATTR_SERVICE_INSTANCE_ID]: SecureRandom.uuidV4Unsafe(), ...resource.attributes } }, ...logs }).pipe(
                          Layer.provide([
                              Effect.serviceOption(HttpClient.HttpClient).pipe(Effect.map(Option.match({ onNone: () => layerNodeHttp, onSome: Layer.succeed(HttpClient.HttpClient) })), Layer.unwrap),
                              ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_TIMEOUT: `${Duration.toMillis(shutdownTimeout)}` })),
                          ]),
                      )
                    : LogRecord.layer(exporters, logs),
            ),
            Layer.provideMerge(
                metrics ??
                    isExported('METRICS').pipe(
                        Effect.map((exported) => (exported ? runtimeMetrics() : Layer.empty)),
                        Layer.unwrap,
                    ),
            ),
            Layer.provideMerge([Layer.succeed(Logger.LogToStderr, true), parentContext]),
        );
    }, Layer.unwrap),
    logDirectory,
    configProvider: (name: string, ...preferences: readonly ConfigProvider.ConfigProvider[]) =>
        Array.reduce([...preferences, ConfigProvider.constantCase(ConfigProvider.fromEnv()), ConfigProvider.fromUnknown(Struct.Record(['HOME', 'USERPROFILE'], homedir()))], ConfigProvider.fromEnv().pipe(ConfigProvider.nested(name), ConfigProvider.constantCase), (chain, next) => ConfigProvider.orElse(chain, next)),
    teardown: ((exit, onExit) => (isInterrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit))) satisfies Runtime.Teardown,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
