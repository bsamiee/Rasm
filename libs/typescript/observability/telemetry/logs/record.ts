import { ATTR_CODE_FUNCTION_NAME, ATTR_CODE_STACKTRACE, ATTR_EXCEPTION_MESSAGE, ATTR_EXCEPTION_STACKTRACE, ATTR_EXCEPTION_TYPE, ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Context, Effect, ErrorReporter, Filter, Formatter, Function, Iterable, Layer, Logger, LogLevel, Option, Order, Predicate, Record, Redactable, References, Schema, type Scope, String, Struct, Tracer, Tuple, pipe } from 'effect';
import type { OtlpResource } from 'effect/observability';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STACK_FRAME = /(?<=\(|at (?:async )?)(?!async )(?<file>[^\n\r\(\)]+?):(?<line>\d+):(?<column>\d+)(?=\)|\r?$)/gmv;
const NEEDS_QUOTING = /[\s\p{Cc}"=]/v;
const INVALID_KEY_CHAR = new RegExp(NEEDS_QUOTING.source, 'gv');
const VALID_TRACE_ID = /^(?!0{32}$)[\da-f]{32}$/iv;
const VALID_SPAN_ID = /^(?!0{16}$)[\da-f]{16}$/iv;
const SEVERITY_NUMBERS: Record.ReadonlyRecord<LogLevel.LogLevel, number> = { All: 0, Trace: 1, Debug: 5, Info: 9, Warn: 13, Error: 17, Fatal: 21, None: 0 };

// --- [MODELS] --------------------------------------------------------------------------

const decodeOrigin = Schema.decodeUnknownOption(Schema.Struct({ fileName: Schema.NonEmptyString, lineNumber: Schema.Int, columnNumber: Schema.Int }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const sourceMaps = Option.liftPredicate(
    globalThis,
    (host): host is typeof globalThis & { readonly process: { readonly getBuiltinModule: (id: string) => unknown } } => Predicate.hasProperty(host, 'process') && Predicate.hasProperty(host.process, 'getBuiltinModule') && Predicate.isFunction(host.process.getBuiltinModule),
).pipe(
    Option.flatMap((host) => Option.liftThrowable(() => host.process.getBuiltinModule('node:module'))()),
    Option.filter((mod): mod is { readonly findSourceMap: (path: string) => { readonly findOrigin: (line: number, column: number) => unknown } | undefined } => Predicate.hasProperty(mod, 'findSourceMap') && Predicate.isFunction(mod.findSourceMap)),
    Option.map((mod) => mod.findSourceMap),
);

const formatValue = (value: unknown) => {
    const redacted = Redactable.redact(value);
    return Predicate.isString(redacted) ? redacted : Formatter.format(redacted);
};

const ancestors = (first: Option.Option<Tracer.AnySpan>) =>
    Iterable.unfold(
        first,
        Option.map((span) => Tuple.make(span, span._tag === 'Span' ? span.parent : Option.none())),
    );

const resolveStack = (stack: string) =>
    sourceMaps.pipe(
        Option.map((lookup) =>
            stack.replaceAll(STACK_FRAME, (location, file: string, line: string, column: string) =>
                Option.liftThrowable(() => lookup(file)?.findOrigin(Number(line), Number(column)))().pipe(
                    Option.flatMap(decodeOrigin),
                    Option.map(({ fileName, lineNumber, columnNumber }) => `${fileName}:${lineNumber}:${columnNumber}`),
                    Option.getOrElse(Function.constant(location)),
                ),
            ),
        ),
        Option.getOrElse(Function.constant(stack)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const reporter = ErrorReporter.make(({ error, severity, attributes, fiber }) => {
    Cause.fail(error).pipe(Effect.logWithLevel(severity), Effect.annotateLogs(attributes), Effect.runSyncExitWith(fiber.context));
});

const LogRecord = {
    make: (resource: Parameters<typeof OtlpResource.make>[0] = {}) => {
        const resourceAttributes = { ...resource.attributes, ...Record.filter({ [ATTR_SERVICE_NAME]: resource.serviceName, [ATTR_SERVICE_VERSION]: resource.serviceVersion }, Predicate.isTruthy) };
        const serviceScope = Option.fromUndefinedOr(resourceAttributes[ATTR_SERVICE_NAME]).pipe(Option.filter(Predicate.isString), Option.filter(String.isNonEmpty));
        return Logger.make(({ cause, date, fiber, logLevel, message }: Logger.Options<unknown>) => {
            const span = Context.getOption(fiber.context, Tracer.ParentSpan);
            const errors = Cause.prettyErrors(cause, { includeCauseInStack: true });
            const text = Array.map(Array.ensure(message), formatValue);
            const frame = LogLevel.isGreaterThanOrEqualTo(logLevel, 'Warn') ? Option.fromUndefinedOr(fiber.getRef(References.CurrentStackFrame)) : Option.none();
            const eventMillis = date.getTime();
            return {
                timestamp: date.toISOString().replace('Z', '000Z'),
                severity_text: String.toUpperCase(logLevel),
                severity_number: SEVERITY_NUMBERS[logLevel],
                body: (Array.isReadonlyArrayNonEmpty(text) ? text : Array.map(errors, Struct.get('message'))).join(' '),
                ...span.pipe(
                    Option.filter((current) => current._tag === 'Span'),
                    Option.map(Struct.get('name')),
                    Option.filter(String.isNonEmpty),
                    Option.orElse(() => serviceScope),
                    Option.bindTo('scope'),
                    Option.getOrUndefined,
                ),
                ...span.pipe(
                    ancestors,
                    Iterable.findFirst((candidate) => {
                        const trace_id = candidate.traceId.padStart(32, '0');
                        const span_id = candidate.spanId;
                        return !Context.get(candidate.annotations, Tracer.DisablePropagation) && VALID_TRACE_ID.test(trace_id) && VALID_SPAN_ID.test(span_id) ? Option.some({ trace_id, span_id, trace_flags: candidate.sampled ? '01' : '00' }) : Option.none();
                    }),
                    Option.getOrUndefined,
                ),
                attributes: {
                    ...fiber.getRef(References.CurrentLogAnnotations),
                    'effect.fiberId': fiber.id,
                    ...Record.fromIterableWith(fiber.getRef(References.CurrentLogSpans), ([label, startTime]) => [`effect.log_span.${label}`, eventMillis - startTime]),
                    ...Array.head(errors).pipe(
                        Option.map((first) => ({ [ATTR_EXCEPTION_TYPE]: first.name, [ATTR_EXCEPTION_MESSAGE]: first.message, [ATTR_EXCEPTION_STACKTRACE]: resolveStack(errors.map((error) => error.stack ?? error.message).join('\n')) })),
                        Option.getOrUndefined,
                    ),
                    ...frame.pipe(
                        Option.map((current) => ({ [ATTR_CODE_FUNCTION_NAME]: current.name, ...Option.fromUndefinedOr(current.stack()).pipe(Option.map(resolveStack), Option.bindTo(ATTR_CODE_STACKTRACE), Option.getOrUndefined) })),
                        Option.getOrUndefined,
                    ),
                },
                resource: resourceAttributes,
            };
        });
    },
    formatText: ({ body, attributes }: { readonly body: string; readonly attributes: Record.ReadonlyRecord<string, unknown> }) =>
        [
            body,
            ...Record.keys(attributes)
                .filter((key) => attributes[key] !== undefined)
                .toSorted(Order.String)
                .map((key) => {
                    const text = formatValue(attributes[key]);
                    return `${(key === '' ? '_' : key).replaceAll(INVALID_KEY_CHAR, '_')}=${text === '' || NEEDS_QUOTING.test(text) ? Formatter.formatJson(text) : text}`;
                }),
        ]
            .filter(String.isNonEmpty)
            .join(' '),
    layer: <A, E, R>(
        exporters: Layer.Layer<A, E, R>,
        { sinks, level, filter = {} }: { readonly sinks: readonly (Logger.Logger<unknown, unknown> | Effect.Effect<Logger.Logger<unknown, unknown>, never, Scope.Scope>)[]; readonly level?: LogLevel.LogLevel | undefined; readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined },
    ) =>
        Effect.gen(function* () {
            const floor = level ?? (yield* References.MinimumLogLevel);
            const loggers = yield* Logger.CurrentLoggers;
            const threshold = Record.isEmptyRecord(filter)
                ? () => floor
                : (fiber: Logger.Options<unknown>['fiber']) =>
                      pipe(
                          Iterable.appendAll(
                              Record.get(fiber.getRef(References.CurrentLogAnnotations), 'scope').pipe(Option.filter(Predicate.isString), Option.toArray),
                              fiber.context.pipe(Context.getOption(Tracer.ParentSpan), ancestors, Iterable.filterMap(Filter.map(Filter.tagged<Tracer.AnySpan, 'Span'>('Span'), Struct.get('name')))),
                          ),
                          Iterable.findFirst((name) =>
                              Iterable.findFirst(
                                  Iterable.unfold(
                                      Option.some(name),
                                      Option.map((scope) => {
                                          const split = scope.lastIndexOf('.');
                                          return Tuple.make(scope, split === -1 ? Option.none() : Option.some(scope.slice(0, split)));
                                      }),
                                  ),
                                  (scope) => Record.get(filter, scope),
                              ),
                          ),
                          Option.getOrElse(() => floor),
                      );
            return Layer.merge(
                Layer.succeed(References.MinimumLogLevel, Array.min([floor, ...Record.values(filter)], LogLevel.Order)),
                Layer.succeed(
                    Logger.CurrentLoggers,
                    new Set([
                        Logger.make((entry: Logger.Options<unknown>) => {
                            Iterable.forEach(LogLevel.isGreaterThanOrEqualTo(entry.logLevel, threshold(entry.fiber)) ? loggers : Iterable.empty(), (logger) => {
                                logger.log(entry);
                            });
                        }),
                    ]),
                ),
            );
        }).pipe(
            Layer.unwrap,
            Layer.provideMerge(exporters),
            Layer.provideMerge(
                Layer.merge(
                    Logger.layer(sinks, { mergeWithExisting: true }).pipe(Layer.provide(Effect.map(Logger.CurrentLoggers, (loggers) => new Set(Iterable.filter(loggers, (logger) => logger !== Logger.defaultLogger))).pipe(Layer.effect(Logger.CurrentLoggers)))),
                    ErrorReporter.layer([reporter], { mergeWithExisting: true }),
                ),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogRecord };
