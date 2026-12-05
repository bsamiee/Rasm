import type { readFileSync } from 'node:fs';
import type { SourceMap } from 'node:module';
import { isValidSpanId, isValidTraceId, SeverityNumber, TraceFlags } from '@opentelemetry/api';
import { ATTR_CODE_FUNCTION_NAME, ATTR_CODE_STACKTRACE, ATTR_EXCEPTION_MESSAGE, ATTR_EXCEPTION_STACKTRACE, ATTR_EXCEPTION_TYPE, ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Context, Effect, ErrorReporter, Formatter, Layer, Logger, LogLevel, Option, Order, Predicate, Record, Redactable, References, Schema, SchemaTransformation, String, Struct, Tracer } from 'effect';
import type { OtlpResource } from 'effect/observability';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STACK_FRAME = /(?<=\(|at (?:async )?)(?!async )(?<file>[^()\r\n]+?):(?<line>\d+):(?<column>\d+)(?=\)|\r?$)/gmu;
const NEEDS_QUOTING = /[\s"=\p{Cc}]/u;
const INVALID_KEY_CHAR = new RegExp(NEEDS_QUOTING.source, 'gu');

// --- [MODELS] --------------------------------------------------------------------------

const NullableText = Schema.NullOr(Schema.String).pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: (value) => value ?? '', encode: (value) => value })));
const SourceMapJson = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.Literal(3),
        mappings: Schema.String,
        sources: Schema.Array(NullableText),
        sourceRoot: NullableText.pipe(Schema.optionalKey),
    }),
);
const SourceOrigin = Schema.Struct({ fileName: Schema.NonEmptyString, lineNumber: Schema.Int, columnNumber: Schema.Int });
const ConcreteSeverity = Schema.Literals(['Fatal', 'Error', 'Warn', 'Info', 'Debug', 'Trace'] satisfies readonly LogLevel.Severity[]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSeverityNumber = (level: LogLevel.LogLevel) => (level === 'All' || level === 'None' ? SeverityNumber.UNSPECIFIED : SeverityNumber[String.toUpperCase(level)]);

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

const probeSourceMapBuiltins = (runtime: object) =>
    Option.fromNullishOr(Reflect.get(runtime, 'getBuiltinModule')).pipe(
        Option.filter(Predicate.isFunction),
        Option.flatMap(
            Option.liftThrowable((getBuiltinModule) => {
                const fsModule: unknown = Reflect.apply(getBuiltinModule, runtime, ['node:fs']);
                const moduleApi: unknown = Reflect.apply(getBuiltinModule, runtime, ['node:module']);
                return {
                    readFile: Predicate.hasProperty(fsModule, 'readFileSync') ? fsModule.readFileSync : undefined,
                    SourceMapClass: Predicate.hasProperty(moduleApi, 'SourceMap') ? moduleApi.SourceMap : undefined,
                };
            }),
        ),
        Option.filter((builtins): builtins is { readonly readFile: typeof readFileSync; readonly SourceMapClass: typeof SourceMap } => Predicate.isFunction(builtins.readFile) && Predicate.isFunction(builtins.SourceMapClass)),
    );

const createStackResolver = () => {
    const cache = new Map<string, Option.Option<SourceMap>>();
    const builtinsByProcess = new WeakMap<object, Option.Option<{ readonly readFile: typeof readFileSync; readonly SourceMapClass: typeof SourceMap }>>();
    const load = (file: string, readFile: typeof readFileSync, SourceMapClass: typeof SourceMap) => {
        const parsed = URL.parse(file);
        if (parsed !== null && parsed.protocol !== 'file:' && parsed.protocol.length > 2) {
            return Option.none<SourceMap>();
        }
        const path = parsed?.protocol === 'file:' ? Object.assign(parsed, { pathname: `${parsed.pathname}.map`, search: '', hash: '' }) : `${file}.map`;
        const key = Predicate.isString(path) ? path : path.href;
        const map = cache.getOrInsertComputed(key, () =>
            Option.liftThrowable(() => readFile(path, 'utf-8'))().pipe(
                Option.flatMap(Schema.decodeOption(SourceMapJson)),
                Option.flatMap(Option.liftThrowable(({ version, mappings, sources, sourceRoot }) => new SourceMapClass({ version, mappings, sources: [...sources], file: '', sourceRoot: sourceRoot ?? '', names: [], sourcesContent: [] }))),
            ),
        );
        const oldest = cache.size > 256 ? cache.keys().next().value : undefined;
        if (oldest !== undefined) {
            cache.delete(oldest);
        }
        return map;
    };
    return (stack: string) => {
        const runtime = globalThis.process;
        const builtins = Predicate.isObject(runtime) ? builtinsByProcess.getOrInsertComputed(runtime, probeSourceMapBuiltins) : Option.none();
        if (Option.isNone(builtins)) {
            return stack;
        }
        const { readFile, SourceMapClass } = builtins.value;
        return stack.replaceAll(STACK_FRAME, (location, file: string, line: string, column: string) => {
            const sourceMap = load(file, readFile, SourceMapClass);
            if (Option.isNone(sourceMap)) {
                return location;
            }
            const origin = Schema.decodeUnknownOption(SourceOrigin)(sourceMap.value.findOrigin(Number(line), Number(column)));
            return Option.isSome(origin) ? `${origin.value.fileName}:${origin.value.lineNumber}:${origin.value.columnNumber}` : location;
        });
    };
};

const resolveStack = createStackResolver();

const formatErrorStack = (error: Error) => error.stack ?? error.message;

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
            severity_number: toSeverityNumber(logLevel),
            body: (Array.isReadonlyArrayNonEmpty(text) ? text : Array.map(errors, Struct.get('message'))).join(' '),
            ...(scope === undefined ? undefined : { scope }),
            ...resolveTraceContext(span),
            attributes: {
                ...fiber.getRef(References.CurrentLogAnnotations),
                'effect.fiberId': fiber.id,
                ...Record.fromIterableWith(fiber.getRef(References.CurrentLogSpans), ([label, startTime]) => [`effect.log_span.${label}`, eventMillis - startTime]),
                ...(Array.isReadonlyArrayNonEmpty(errors) ? { [ATTR_EXCEPTION_TYPE]: errors[0].name, [ATTR_EXCEPTION_MESSAGE]: errors[0].message, [ATTR_EXCEPTION_STACKTRACE]: resolveStack(Array.map(errors, formatErrorStack).join('\n')) } : undefined),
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
                return `${(key === '' ? '_' : key).replaceAll(INVALID_KEY_CHAR, '_')}=${text === '' || NEEDS_QUOTING.test(text) ? JSON.stringify(text) : text}`;
            }),
    ].join(' ');

// --- [COMPOSITION] ---------------------------------------------------------------------

const createErrorReporter = (): ErrorReporter.ErrorReporter => {
    const reported = new WeakSet<Cause.Cause<unknown> | object>();
    return {
        [ErrorReporter.TypeId]: ErrorReporter.TypeId,
        report({ cause, fiber }) {
            if (reported.has(cause)) {
                return;
            }
            reported.add(cause);
            cause.reasons.forEach((reason) => {
                if (reason._tag === 'Interrupt') {
                    return;
                }
                const original = reason._tag === 'Fail' ? reason.error : reason.defect;
                const isObject = Predicate.isObjectOrArray(original);
                if ((isObject && reported.has(original)) || ErrorReporter.isIgnored(original)) {
                    return;
                }
                if (isObject) {
                    reported.add(original);
                }
                const rawSeverity = Predicate.hasProperty(original, ErrorReporter.severity) ? original[ErrorReporter.severity] : undefined;
                const severity = Schema.is(ConcreteSeverity)(rawSeverity) ? rawSeverity : 'Error';
                const attributes = isObject ? ErrorReporter.getAttributes(original) : {};
                Cause.fromReasons([reason]).pipe(Effect.logWithLevel(severity), Effect.annotateLogs(attributes), Effect.runSyncExitWith(fiber.context));
            });
        },
    };
};

const errorReporter = createErrorReporter();

const withoutDefaultLogger = Effect.map(Logger.CurrentLoggers, (loggers) => new Set(loggers).difference(new Set([Logger.defaultLogger]))).pipe(Layer.effect(Logger.CurrentLoggers));

const layer = <const Sinks extends Parameters<typeof Logger.layer>[0]>(sinks: Sinks) => Layer.merge(Logger.layer(sinks, { mergeWithExisting: true }).pipe(Layer.provide(withoutDefaultLogger)), ErrorReporter.layer([errorReporter], { mergeWithExisting: true }));

const LogRecord = { make, formatText, layer } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogRecord };
