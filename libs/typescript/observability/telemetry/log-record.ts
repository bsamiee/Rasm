import type { readFileSync } from 'node:fs';
import type { SourceMap } from 'node:module';
import { isValidSpanId, isValidTraceId, SeverityNumber, TraceFlags } from '@opentelemetry/api';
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
const resolveTraceContext = (span: Tracer.AnySpan | undefined): { readonly trace_id: string; readonly span_id: string; readonly trace_flags: string } | undefined => {
    if (span === undefined) {
        return undefined;
    }
    const traceId = Context.get(span.annotations, Tracer.DisablePropagation) ? '' : span.traceId.padStart(32, '0');
    if (isValidTraceId(traceId) && isValidSpanId(span.spanId)) {
        return { trace_id: traceId, span_id: span.spanId, trace_flags: (span.sampled ? TraceFlags.SAMPLED : TraceFlags.NONE).toString(16).padStart(2, '0') };
    }
    return span._tag === 'Span' ? span.parent.pipe(Option.getOrUndefined, resolveTraceContext) : undefined;
};
const isExplicitInfo = (cause: Cause.Cause<unknown>, error: Error) => {
    if (Predicate.hasProperty(error, ErrorReporter.severity)) {
        return error[ErrorReporter.severity] === 'Info';
    }
    return cause.reasons.some((reason) => {
        if (reason._tag === 'Interrupt') {
            return false;
        }
        const original = reason._tag === 'Fail' ? reason.error : reason.defect;
        if (!Predicate.hasProperty(original, ErrorReporter.severity) || original[ErrorReporter.severity] !== 'Info') {
            return false;
        }
        const name = Predicate.hasProperty(original, 'name') && Predicate.isString(original.name) ? original.name : 'Error';
        if (name !== error.name) {
            return false;
        }
        const message = Predicate.hasProperty(original, 'message') && Predicate.isString(original.message) ? original.message : Cause.prettyErrors(Cause.fail(original))[0]?.message;
        return message === error.message;
    });
};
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
        ...(resource.serviceName !== undefined && resource.serviceName !== '' ? { [ATTR_SERVICE_NAME]: resource.serviceName } : undefined),
        ...(resource.serviceVersion !== undefined && resource.serviceVersion !== '' ? { [ATTR_SERVICE_VERSION]: resource.serviceVersion } : undefined),
    };
    const defaultScope = Predicate.isString(resourceAttributes[ATTR_SERVICE_NAME]) && resourceAttributes[ATTR_SERVICE_NAME] !== '' ? resourceAttributes[ATTR_SERVICE_NAME] : undefined;
    return Logger.make(({ cause, date, fiber, logLevel, message }: Logger.Options<unknown>) => {
        const span = Context.getOrUndefined(fiber.context, Tracer.ParentSpan);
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
            ...UndefinedOr.map((span?._tag === 'Span' && span.name !== '' ? span.name : undefined) ?? defaultScope, (name) => ({ scope: name })),
            ...resolveTraceContext(span),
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
        ...Record.keys(attributes)
            .filter((key) => attributes[key] !== undefined)
            .toSorted(Order.String)
            .map((key) => {
                const text = formatValue(attributes[key]);
                return `${(key === '' ? '_' : key).replaceAll(INVALID_KEY_CHAR, '_')}=${text === '' || NEEDS_QUOTING.test(text) ? JSON.stringify(text) : text}`;
            }),
    ].join(' ');

const errorReporter = ErrorReporter.make(({ cause, error, severity, attributes, fiber }) => Cause.fail(error).pipe(Effect.logWithLevel(severity !== 'Info' || isExplicitInfo(cause, error) ? severity : 'Error'), Effect.annotateLogs(attributes), Effect.runSyncWith(fiber.context)<void, never>));

// --- [COMPOSITION] ---------------------------------------------------------------------

const withoutDefaultLogger = Effect.map(Logger.CurrentLoggers, (loggers) => new Set(Iterable.filter(loggers, (logger) => logger !== Logger.defaultLogger))).pipe(Layer.effect(Logger.CurrentLoggers));

const layer = <const Sinks extends Parameters<typeof Logger.layer>[0]>(sinks: Sinks) => Layer.merge(Logger.layer(sinks, { mergeWithExisting: true }).pipe(Layer.provide(withoutDefaultLogger)), ErrorReporter.layer([errorReporter], { mergeWithExisting: true }));

const LogRecord = { make, json, formatText, errorReporter, layer };

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogRecord };
