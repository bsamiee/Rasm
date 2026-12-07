import type { findSourceMap } from 'node:module';
import { isValidSpanId, isValidTraceId, SeverityNumber, TraceFlags } from '@opentelemetry/api';
import { ATTR_CODE_FUNCTION_NAME, ATTR_CODE_STACKTRACE, ATTR_EXCEPTION_MESSAGE, ATTR_EXCEPTION_STACKTRACE, ATTR_EXCEPTION_TYPE, ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Context, Effect, ErrorReporter, Formatter, Function, Layer, Logger, LogLevel, Match, Option, Order, Predicate, Record, Redactable, References, Schema, String, Struct, Tracer } from 'effect';
import type { OtlpResource } from 'effect/observability';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STACK_FRAME = /(?<=\(|at (?:async )?)(?!async )(?<file>[^()\r\n]+?):(?<line>\d+):(?<column>\d+)(?=\)|\r?$)/gmu;
const NEEDS_QUOTING = /[\s"=\p{Cc}]/u;
const INVALID_KEY_CHAR = new RegExp(NEEDS_QUOTING.source, 'gu');

// --- [MODELS] --------------------------------------------------------------------------

class SourceOrigin extends Schema.Opaque<SourceOrigin>()(Schema.Struct({ fileName: Schema.NonEmptyString, lineNumber: Schema.Int, columnNumber: Schema.Int })) {}

const ConcreteSeverity = Schema.Literals(LogLevel.values.filter((level) => level !== 'All' && level !== 'None'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatValue = (value: unknown) => {
    const redacted = Redactable.redact(value);
    return Predicate.isString(redacted) ? redacted : Formatter.format(redacted);
};

const resolveTraceContext = (span: Tracer.AnySpan | undefined): { readonly trace_id: string; readonly span_id: string; readonly trace_flags: string } | undefined =>
    Option.fromUndefinedOr(span).pipe(
        Option.flatMap((active) => {
            const traceId = Context.get(active.annotations, Tracer.DisablePropagation) ? '' : active.traceId.padStart(32, '0');
            const current = isValidTraceId(traceId) && isValidSpanId(active.spanId) ? Option.some({ trace_id: traceId, span_id: active.spanId, trace_flags: (active.sampled ? TraceFlags.SAMPLED : TraceFlags.NONE).toString(16).padStart(2, '0') }) : Option.none();
            return Option.orElse(current, () => (active._tag === 'Span' ? Option.fromUndefinedOr(active.parent.pipe(Option.getOrUndefined, resolveTraceContext)) : Option.none()));
        }),
        Option.getOrUndefined,
    );

const isFindSourceMap = (value: unknown): value is typeof findSourceMap => Predicate.isFunction(value);

const getFindSourceMap = (): Option.Option<typeof findSourceMap> => {
    const runtime = globalThis.process;
    return Predicate.isObject(runtime) && Predicate.isFunction(runtime.getBuiltinModule) ? Option.liftThrowable(() => runtime.getBuiltinModule('node:module').findSourceMap)().pipe(Option.filter(isFindSourceMap)) : Option.none();
};

const resolveStack = (stack: string) =>
    Option.match(getFindSourceMap(), {
        onNone: Function.constant(stack),
        onSome: (lookupSourceMap) =>
            stack.replaceAll(STACK_FRAME, (location, file: string, line: string, column: string) =>
                Option.liftThrowable(() => lookupSourceMap(file))().pipe(
                    Option.flatMap(Option.fromUndefinedOr),
                    Option.flatMap((sourceMap) => Option.liftThrowable(() => sourceMap.findOrigin(Number(line), Number(column)))()),
                    Option.flatMap(Schema.decodeUnknownOption(SourceOrigin)),
                    Option.map(({ fileName, lineNumber, columnNumber }) => `${fileName}:${lineNumber}:${columnNumber}`),
                    Option.getOrElse(Function.constant(location)),
                ),
            ),
    });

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
        const frameStack = frame?.stack();
        const eventMillis = date.getTime();
        const scope = (span?._tag === 'Span' && span.name !== '' ? span.name : undefined) ?? defaultScope;
        return {
            timestamp: date.toISOString().replace('Z', '000Z'),
            severity_text: String.toUpperCase(logLevel),
            severity_number: logLevel === 'All' || logLevel === 'None' ? SeverityNumber.UNSPECIFIED : SeverityNumber[String.toUpperCase(logLevel)],
            body: (Array.isReadonlyArrayNonEmpty(text) ? text : Array.map(errors, Struct.get('message'))).join(' '),
            ...(scope === undefined ? undefined : { scope }),
            ...resolveTraceContext(span),
            attributes: {
                ...fiber.getRef(References.CurrentLogAnnotations),
                'effect.fiberId': fiber.id,
                ...Record.fromIterableWith(fiber.getRef(References.CurrentLogSpans), ([label, startTime]) => [`effect.log_span.${label}`, eventMillis - startTime]),
                ...(Array.isReadonlyArrayNonEmpty(errors) ? { [ATTR_EXCEPTION_TYPE]: errors[0].name, [ATTR_EXCEPTION_MESSAGE]: errors[0].message, [ATTR_EXCEPTION_STACKTRACE]: resolveStack(Array.map(errors, (error) => error.stack ?? error.message).join('\n')) } : undefined),
                ...(frame === undefined ? undefined : { [ATTR_CODE_FUNCTION_NAME]: frame.name }),
                ...(frameStack === undefined ? undefined : { [ATTR_CODE_STACKTRACE]: resolveStack(frameStack) }),
            },
            resource: resourceAttributes,
        };
    });
};

const formatText = ({ body, attributes }: { readonly body: string; readonly attributes: Record.ReadonlyRecord<string, unknown> }) =>
    [
        ...(body === '' ? [] : [body]),
        ...Record.keys(attributes)
            .filter((key) => attributes[key] !== undefined)
            .toSorted(Order.String)
            .map((key) => {
                const text = formatValue(attributes[key]);
                return `${(key === '' ? '_' : key).replaceAll(INVALID_KEY_CHAR, '_')}=${text === '' || NEEDS_QUOTING.test(text) ? Formatter.formatJson(text) : text}`;
            }),
    ].join(' ');

// --- [COMPOSITION] ---------------------------------------------------------------------

const reportedErrors = new WeakSet<Cause.Cause<unknown> | object>();

const emitReason = (context: Context.Context<never>, reason: Cause.Reason<unknown>, original: unknown, objectEntry: object | undefined): void => {
    const track = objectEntry === undefined ? Function.constVoid : () => reportedErrors.add(objectEntry);
    track();
    const rawSeverity = Predicate.hasProperty(original, ErrorReporter.severity) ? original[ErrorReporter.severity] : undefined;
    const severity = Schema.is(ConcreteSeverity)(rawSeverity) ? rawSeverity : 'Error';
    const attributes = objectEntry === undefined ? {} : ErrorReporter.getAttributes(objectEntry);
    Cause.fromReasons([reason]).pipe(Effect.logWithLevel(severity), Effect.annotateLogs(attributes), Effect.runSyncExitWith(context));
};

const reportReason =
    (context: Context.Context<never>) =>
    (reason: Cause.Reason<unknown>): void => {
        const original = Match.value(reason).pipe(
            Match.tag('Fail', ({ error }) => error),
            Match.tag('Die', ({ defect }) => defect),
            Match.orElse(Function.constUndefined),
        );
        const objectEntry = Predicate.isObjectOrArray(original) ? original : undefined;
        const alreadyReported = objectEntry !== undefined && reportedErrors.has(objectEntry);
        const shouldReport = reason._tag !== 'Interrupt' && !alreadyReported && !ErrorReporter.isIgnored(original);
        (shouldReport ? emitReason : Function.constVoid)(context, reason, original, objectEntry);
    };

const emitCause = (cause: Cause.Cause<unknown>, context: Context.Context<never>): void => {
    reportedErrors.add(cause);
    cause.reasons.forEach(reportReason(context));
};

const errorReporter: ErrorReporter.ErrorReporter = {
    [ErrorReporter.TypeId]: ErrorReporter.TypeId,
    report: ({ cause, fiber }) => (reportedErrors.has(cause) ? undefined : emitCause(cause, fiber.context)),
};

const withoutDefaultLogger = Effect.map(Logger.CurrentLoggers, (loggers) => new Set(loggers).difference(new Set([Logger.defaultLogger]))).pipe(Layer.effect(Logger.CurrentLoggers));

const layer = <const Sinks extends Parameters<typeof Logger.layer>[0]>(sinks: Sinks) => Layer.merge(Logger.layer(sinks, { mergeWithExisting: true }).pipe(Layer.provide(withoutDefaultLogger)), ErrorReporter.layer([errorReporter], { mergeWithExisting: true }));

const LogRecord = { make, formatText, layer } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogRecord };
