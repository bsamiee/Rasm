import type { readFileSync } from 'node:fs';
import type { SourceMap } from 'node:module';
import { SeverityNumber } from '@opentelemetry/api';
import { ATTR_CODE_FUNCTION_NAME, ATTR_CODE_STACKTRACE, ATTR_EXCEPTION_MESSAGE, ATTR_EXCEPTION_STACKTRACE, ATTR_EXCEPTION_TYPE, ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Context, Effect, ErrorReporter, Formatter, Iterable, Layer, Logger, LogLevel, Match, Option, Order, Predicate, Record, Redactable, References, Schema, String, Struct, Tracer, UndefinedOr } from 'effect';
import type { OtlpResource } from 'effect/observability';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STACK_FRAME = /(?<=\(|at (?:async )?)(?!async )(?<file>[^()\r\n]+?):(?<line>\d+):(?<column>\d+)(?=\)|\r?$)/gmu;
const NEEDS_QUOTING = /[\s"=\p{Cc}]/u;
const INVALID_KEY_CHAR = new RegExp(NEEDS_QUOTING.source, 'gu');

// --- [MODELS] --------------------------------------------------------------------------

const SourceMapJson = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.Literal(3),
        mappings: Schema.String,
        sources: Schema.String.pipe(Schema.NullOr, Schema.Array),
        sourceRoot: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
    }),
);
const SourceOrigin = Schema.Struct({ fileName: Schema.NonEmptyString, lineNumber: Schema.Int, columnNumber: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSeverityNumber = Match.type<LogLevel.LogLevel>().pipe(
    Match.whenOr('All', 'None', () => SeverityNumber.UNSPECIFIED),
    Match.orElse((severity) => SeverityNumber[String.toUpperCase(severity)]),
);
const formatValue = (value: unknown) => {
    const redacted = Redactable.redact(value);
    return Predicate.isString(redacted) ? redacted : Formatter.format(redacted);
};
const formatAttribute = (value: unknown) => {
    const text = formatValue(value);
    return text === '' || NEEDS_QUOTING.test(text) ? JSON.stringify(text) : text;
};
const resolveSpan = (span: Tracer.AnySpan | undefined): Tracer.AnySpan | undefined => {
    if (span === undefined || !Context.get(span.annotations, Tracer.DisablePropagation)) {
        return span;
    }
    return span._tag === 'Span' ? span.parent.pipe(Option.getOrUndefined, resolveSpan) : undefined;
};
const isExplicitInfo = (cause: Cause.Cause<unknown>, error: Error) =>
    cause.reasons.some((reason) => {
        if (reason._tag === 'Interrupt') {
            return false;
        }
        const original = reason._tag === 'Fail' ? reason.error : reason.defect;
        if (!Predicate.hasProperty(original, ErrorReporter.severity) || original[ErrorReporter.severity] !== 'Info') {
            return false;
        }
        const sameName = !Predicate.hasProperty(original, 'name') || !Predicate.isString(original.name) || original.name === error.name;
        const sameMessage = !Predicate.hasProperty(original, 'message') || !Predicate.isString(original.message) || original.message === error.message;
        return sameName && sameMessage;
    });
const sourceMaps = new Map<string, Option.Option<SourceMap>>();
const loadSourceMap = (file: string, readFile: typeof readFileSync, SourceMapClass: typeof SourceMap) => {
    const parsed = URL.parse(file);
    if (parsed !== null && parsed.protocol !== 'file:' && parsed.protocol.length > 2) {
        return Option.none<SourceMap>();
    }
    const path = parsed?.protocol === 'file:' ? Object.assign(parsed, { pathname: `${parsed.pathname}.map`, search: '', hash: '' }) : `${file}.map`;
    const key = Predicate.isString(path) ? path : path.href;
    const cached = sourceMaps.get(key);
    if (cached !== undefined) {
        return cached;
    }
    const map = Option.liftThrowable(() => readFile(path, 'utf-8'))().pipe(
        Option.flatMap(Schema.decodeOption(SourceMapJson)),
        Option.flatMap(Option.liftThrowable(({ version, mappings, sources, sourceRoot }) => new SourceMapClass({ version, mappings, sources: sources.map((source) => source ?? ''), file: '', sourceRoot: sourceRoot ?? '', names: [], sourcesContent: [] }))),
    );
    const oldest = sourceMaps.size >= 256 ? sourceMaps.keys().next().value : undefined;
    if (oldest !== undefined) {
        sourceMaps.delete(oldest);
    }
    sourceMaps.set(key, map);
    return map;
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
    return stack.replaceAll(STACK_FRAME, (location, file: string, line: string, column: string) =>
        loadSourceMap(file, readFile, SourceMapClass).pipe(
            Option.flatMap((sourceMap) => Schema.decodeUnknownOption(SourceOrigin)(sourceMap.findOrigin(Number(line), Number(column)))),
            Option.match({ onNone: () => location, onSome: ({ fileName, lineNumber, columnNumber }) => `${fileName}:${lineNumber}:${columnNumber}` }),
        ),
    );
};

const make = (resource: Parameters<typeof OtlpResource.make>[0] = {}) => {
    const resourceAttributes = {
        ...resource.attributes,
        ...UndefinedOr.map(resource.serviceName, (name) => ({ [ATTR_SERVICE_NAME]: name })),
        ...UndefinedOr.map(resource.serviceVersion, (version) => ({ [ATTR_SERVICE_VERSION]: version })),
    };
    return Logger.make(({ cause, date, fiber, logLevel, message }: Logger.Options<unknown>) => {
        const span = Context.getOrUndefined(fiber.context, Tracer.ParentSpan);
        const traceSpan = resolveSpan(span);
        const errors = Array.isReadonlyArrayNonEmpty(cause.reasons) ? Cause.prettyErrors(cause, { includeCauseInStack: true }) : [];
        const text = Array.map(Array.ensure(message), formatValue);
        const frame = LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn') ? fiber.getRef(References.CurrentStackFrame) : undefined;
        const logSpans = fiber.getRef(References.CurrentLogSpans);
        const eventMillis = date.getTime();
        return {
            timestamp: date.toISOString().replace('Z', '000Z'),
            severity_text: String.toUpperCase(logLevel),
            severity_number: toSeverityNumber(logLevel),
            body: (Array.isReadonlyArrayNonEmpty(text) ? text : Array.map(errors, Struct.get('message'))).join(' '),
            ...UndefinedOr.map((span?._tag === 'Span' ? span.name : undefined) ?? resource.serviceName, (name) => ({ scope: name })),
            ...UndefinedOr.map(traceSpan, ({ traceId, spanId, sampled }) => ({ trace_id: traceId.padStart(32, '0'), span_id: spanId, trace_flags: sampled ? ('01' as const) : ('00' as const) })),
            attributes: {
                ...fiber.getRef(References.CurrentLogAnnotations),
                'effect.fiberId': fiber.id,
                ...(Array.isReadonlyArrayNonEmpty(logSpans) ? Record.fromIterableWith(logSpans, ([label, startTime]) => [`effect.log_span.${label}`, eventMillis - startTime]) : undefined),
                ...(Array.isReadonlyArrayNonEmpty(errors) ? { [ATTR_EXCEPTION_TYPE]: errors[0].name, [ATTR_EXCEPTION_MESSAGE]: errors[0].message, [ATTR_EXCEPTION_STACKTRACE]: resolveStack(Array.map(errors, (error) => error.stack ?? error.message).join('\n')) } : undefined),
                ...UndefinedOr.map(frame, ({ name }) => ({ [ATTR_CODE_FUNCTION_NAME]: name })),
                ...UndefinedOr.map(frame?.stack(), (stack) => ({ [ATTR_CODE_STACKTRACE]: resolveStack(stack) })),
            },
            resource: resourceAttributes,
        };
    });
};

const json = (resource?: Parameters<typeof OtlpResource.make>[0]) => Logger.map(make(resource), Formatter.formatJson);

const formatText = ({ body, attributes }: { readonly body: string; readonly attributes: Record.ReadonlyRecord<string, unknown> }) =>
    [
        ...(body === '' ? [] : [body]),
        ...Array.sort(
            Record.keys(attributes).filter((key) => attributes[key] !== undefined),
            Order.String,
        ).map((key) => `${key.replaceAll(INVALID_KEY_CHAR, '_')}=${formatAttribute(attributes[key])}`),
    ].join(' ');

const errorReporter = ErrorReporter.make(({ cause, error, severity, attributes, fiber }) => Cause.fail(error).pipe(Effect.logWithLevel(severity !== 'Info' || isExplicitInfo(cause, error) ? severity : 'Error'), Effect.annotateLogs(attributes), Effect.runSyncWith(fiber.context)<void, never>));

// --- [COMPOSITION] ---------------------------------------------------------------------

const withoutDefaultLogger = Effect.map(Logger.CurrentLoggers, (loggers) => new Set(Iterable.filter(loggers, (logger) => logger !== Logger.defaultLogger))).pipe(Layer.effect(Logger.CurrentLoggers));

const layer = <const Sinks extends Parameters<typeof Logger.layer>[0]>(sinks: Sinks) => Layer.merge(Logger.layer(sinks, { mergeWithExisting: true }).pipe(Layer.provide(withoutDefaultLogger)), ErrorReporter.layer([errorReporter], { mergeWithExisting: true }));

const LogRecord = { make, json, formatText, errorReporter, layer } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogRecord };
