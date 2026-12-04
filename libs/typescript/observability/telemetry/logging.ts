import type { readFileSync } from 'node:fs';
import type { SourceMap } from 'node:module';
import { SeverityNumber } from '@opentelemetry/api';
import { ATTR_CODE_FUNCTION_NAME, ATTR_CODE_STACKTRACE, ATTR_EXCEPTION_MESSAGE, ATTR_EXCEPTION_STACKTRACE, ATTR_EXCEPTION_TYPE, ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Context, Effect, ErrorReporter, type Fiber, Formatter, Iterable, Layer, Logger, LogLevel, Match, Option, Order, Predicate, Record, References, Schema, String, Struct, Tracer, UndefinedOr } from 'effect';
import type { OtlpResource } from 'effect/observability';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STACK_FRAME = /(?<=\(|at (?:async )?)(?!async )(?<file>[^()\r\n]+?):(?<line>\d+):(?<column>\d+)(?=\)|\r?$)/gmu;

// --- [MODELS] --------------------------------------------------------------------------

const SourceMapJson = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.Literal(3),
        mappings: Schema.String,
        sources: Schema.String.pipe(Schema.NullOr, Schema.Array),
    }),
);
const SourceOrigin = Schema.Struct({ fileName: Schema.NonEmptyString, lineNumber: Schema.Int, columnNumber: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSeverityNumber = Match.type<LogLevel.LogLevel>().pipe(
    Match.whenOr('All', 'None', () => SeverityNumber.UNSPECIFIED),
    Match.orElse((severity) => SeverityNumber[String.toUpperCase(severity)]),
);
const formatValue = (value: unknown) => (Predicate.isString(value) ? value : Formatter.format(value));
const sourceMaps = new Map<string, Option.Option<SourceMap>>();
const loadSourceMap = (file: string, readFile: typeof readFileSync, SourceMapClass: typeof SourceMap) => {
    const parsed = URL.parse(file);
    if (parsed !== null && parsed.protocol !== 'file:' && parsed.protocol.length > 2) {
        return Option.none<SourceMap>();
    }
    const path = parsed?.protocol === 'file:' ? Object.assign(parsed, { pathname: `${parsed.pathname}.map`, search: '', hash: '' }) : `${file}.map`;
    return Option.liftThrowable(() => readFile(path, 'utf-8'))().pipe(
        Option.flatMap(Schema.decodeOption(SourceMapJson)),
        Option.flatMap(Option.liftThrowable(({ version, mappings, sources }) => new SourceMapClass({ version, mappings, sources: sources.map((source) => source ?? ''), file: '', sourceRoot: '', names: [], sourcesContent: [] }))),
    );
};
const resolveStack = (stack: string) => {
    const host = Option.fromNullishOr(globalThis.process).pipe(
        Option.filter((runtime) => Predicate.isFunction(Reflect.get(runtime, 'getBuiltinModule'))),
        Option.flatMap(Option.liftThrowable((runtime) => ({ readFile: runtime.getBuiltinModule('node:fs').readFileSync, SourceMapClass: runtime.getBuiltinModule('node:module').SourceMap }))),
        Option.filter(({ readFile, SourceMapClass }) => Predicate.isFunction(readFile) && Predicate.isFunction(SourceMapClass)),
    );
    if (Option.isNone(host)) {
        return stack;
    }
    const { readFile, SourceMapClass } = host.value;
    return stack.replaceAll(STACK_FRAME, (location, file: string, line: string, column: string) => {
        const map = sourceMaps.getOrInsertComputed(file, () => loadSourceMap(file, readFile, SourceMapClass));
        return Option.flatMap(map, (sourceMap) => Schema.decodeUnknownOption(SourceOrigin)(sourceMap.findOrigin(Number(line), Number(column)))).pipe(Option.match({ onNone: () => location, onSome: ({ fileName, lineNumber, columnNumber }) => `${fileName}:${lineNumber}:${columnNumber}` }));
    });
};
const errorReporter = ErrorReporter.make(({ error, severity, attributes, fiber }) => Cause.fail(error).pipe(Effect.logWithLevel(severity !== 'Info' || Predicate.hasProperty(error, ErrorReporter.severity) ? severity : 'Error'), Effect.annotateLogs(attributes), Effect.runSyncWith(fiber.context)<void, never>));
const scopeFloor = (minimum: LogLevel.LogLevel, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>) => {
    const floors = new Map<string, LogLevel.LogLevel>();
    return (fiber: Fiber.Fiber<unknown, unknown>) => {
        const span = Context.getOrUndefined(fiber.context, Tracer.ParentSpan);
        if (span?._tag !== 'Span') {
            return minimum;
        }
        const floor = floors.get(span.name);
        if (floor !== undefined) {
            return floor;
        }
        const parts = String.split(span.name, '.');
        const level = Array.findFirst(
            Array.makeBy(parts.length, (trim) => parts.slice(0, parts.length - trim).join('.')),
            (ancestor) => Record.get(scopes, ancestor),
        ).pipe(Option.getOrElse(() => minimum));
        floors.set(span.name, level);
        return level;
    };
};
const filterLoggers = (allow: (entry: Logger.Options<unknown>) => boolean) => (loggers: ReadonlySet<Logger.Logger<unknown, unknown>>) => new Set(Iterable.map(loggers, (logger) => Logger.make((entry: Logger.Options<unknown>): unknown => (allow(entry) ? logger.log(entry) : undefined))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const withoutDefaultLogger = Effect.map(Logger.CurrentLoggers, (loggers) => new Set(Iterable.filter(loggers, (logger) => logger !== Logger.defaultLogger))).pipe(Layer.effect(Logger.CurrentLoggers));

const Logging = {
    record: (resource: Parameters<typeof OtlpResource.make>[0] = {}) => {
        const resourceAttributes = {
            ...resource.attributes,
            ...UndefinedOr.map(resource.serviceName, (name) => ({ [ATTR_SERVICE_NAME]: name })),
            ...UndefinedOr.map(resource.serviceVersion, (version) => ({ [ATTR_SERVICE_VERSION]: version })),
        };
        return Logger.make(({ cause, date, fiber, logLevel, message }: Logger.Options<unknown>) => {
            const span = Context.getOrUndefined(fiber.context, Tracer.ParentSpan);
            const errors = Array.isReadonlyArrayNonEmpty(cause.reasons) ? Cause.prettyErrors(cause, { includeCauseInStack: true }) : [];
            const text = Array.map(Array.ensure(message), formatValue);
            const frame = LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn') ? fiber.getRef(References.CurrentStackFrame) : undefined;
            const logSpans = fiber.getRef(References.CurrentLogSpans);
            return {
                timestamp: date.toISOString().replace('Z', '000Z'),
                severity_text: String.toUpperCase(logLevel),
                severity_number: toSeverityNumber(logLevel),
                body: (Array.isReadonlyArrayNonEmpty(text) ? text : Array.map(errors, Struct.get('message'))).join(' '),
                ...UndefinedOr.map((span?._tag === 'Span' ? span.name : undefined) ?? resource.serviceName, (name) => ({ scope: name })),
                ...UndefinedOr.map(span, ({ traceId, spanId, sampled }) => ({ trace_id: traceId, span_id: spanId, trace_flags: sampled ? ('01' as const) : ('00' as const) })),
                attributes: {
                    ...fiber.getRef(References.CurrentLogAnnotations),
                    ...(Array.isReadonlyArrayNonEmpty(logSpans) ? Record.fromIterableWith(logSpans, ([label, startTime]) => [`effect.log_span.${label}`, date.getTime() - startTime]) : undefined),
                    ...(Array.isReadonlyArrayNonEmpty(errors) ? { [ATTR_EXCEPTION_TYPE]: errors[0].name, [ATTR_EXCEPTION_MESSAGE]: errors[0].message, [ATTR_EXCEPTION_STACKTRACE]: resolveStack(Array.map(errors, (error) => error.stack ?? error.message).join('\n')) } : undefined),
                    ...UndefinedOr.map(frame, ({ name }) => ({ [ATTR_CODE_FUNCTION_NAME]: name })),
                    ...UndefinedOr.map(frame?.stack(), (stack) => ({ [ATTR_CODE_STACKTRACE]: resolveStack(stack) })),
                },
                resource: resourceAttributes,
            };
        });
    },
    formatText: ({ body, attributes }: { readonly body: string; readonly attributes: Record.ReadonlyRecord<string, unknown> }) =>
        [
            ...(body === '' ? [] : [body]),
            ...Array.sort(
                Record.keys(attributes).filter((key) => attributes[key] !== undefined),
                Order.String,
            ).map((key) => `${key}=${formatValue(attributes[key])}`),
        ].join(' '),
    layer: <const Sinks extends Parameters<typeof Logger.layer>[0]>(sinks: Sinks) => Layer.merge(Logger.layer(sinks, { mergeWithExisting: true }).pipe(Layer.provide(withoutDefaultLogger)), ErrorReporter.layer([errorReporter], { mergeWithExisting: true })),
    filter: (minimum: LogLevel.LogLevel, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>, options?: { readonly enforceFloor?: boolean | undefined }) => {
        const hasScopes = !Record.isEmptyRecord(scopes);
        if (!hasScopes && options?.enforceFloor !== true) {
            return Layer.succeed(References.MinimumLogLevel, minimum);
        }
        const floor = hasScopes ? scopeFloor(minimum, scopes) : undefined;
        const allow = floor === undefined ? (entry: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(entry.logLevel, minimum) : (entry: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(entry.logLevel, floor(entry.fiber));
        const threshold = hasScopes ? Array.min([minimum, ...Record.values(scopes)], LogLevel.Order) : minimum;
        return Layer.merge(Layer.succeed(References.MinimumLogLevel, threshold), Layer.effect(Logger.CurrentLoggers, Effect.map(Logger.CurrentLoggers, filterLoggers(allow))));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Logging };
