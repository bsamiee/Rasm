import { Array, Context, Effect, Iterable, Layer, Logger, LogLevel, MutableRef, Option, Record, References, Schema, SchemaGetter, SchemaTransformation, String, Tracer } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface FilterRules {
    readonly level: LogLevel.LogLevel;
    readonly scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>;
}

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const Level = Token.pipe(Schema.decodeTo(Schema.Literals(['all', 'trace', 'debug', 'info', 'notice', 'warn', 'warning', 'error', 'fatal', 'critical', 'none']).transform(['All', 'Trace', 'Debug', 'Info', 'Info', 'Warn', 'Warn', 'Error', 'Fatal', 'Fatal', 'None'])));
const ScopeName = Schema.Trim.check(Schema.isNonEmpty(), Schema.isPattern(/^[^=,]+$/u));
const Scope = Schema.String.pipe(
    Schema.decodeTo(Schema.Array(Schema.String), {
        decode: SchemaGetter.split({ separator: '=' }),
        encode: SchemaGetter.transform((entry) => entry.join('=')),
    }),
    Schema.decodeTo(Schema.Tuple([ScopeName, Level])),
);
const Scopes = Schema.String.pipe(
    Schema.decodeTo(Schema.Array(Schema.String), {
        decode: SchemaGetter.split().pipe(SchemaGetter.map((entries) => entries.map(String.trim).filter(String.isNonEmpty))),
        encode: SchemaGetter.transform((entries) => entries.join(',')),
    }),
    Schema.decodeTo(Schema.Array(Scope)),
    Schema.decodeTo(Schema.Record(Schema.String, Schema.Literals(LogLevel.values)), {
        decode: SchemaGetter.transform(Record.fromEntries),
        encode: SchemaGetter.transform(Record.toEntries),
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class LogFilter extends Context.Service<
    LogFilter,
    {
        readonly level: Effect.Effect<LogLevel.LogLevel>;
        readonly scopes: Effect.Effect<Record.ReadonlyRecord<string, LogLevel.LogLevel>>;
        readonly setLevel: (level: LogLevel.LogLevel) => Effect.Effect<void>;
        readonly setScopes: (scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>) => Effect.Effect<void>;
        readonly update: (rules: { readonly level?: LogLevel.LogLevel | undefined; readonly scopes?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined }) => Effect.Effect<void>;
    }
>()('@rasm/telemetry/log-filter/LogFilter') {
    static readonly Level = Level;
    static readonly Scope = Scope;
    static readonly Scopes = Scopes;
    static readonly layer = (level: LogLevel.LogLevel, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel> = {}, options?: { readonly enforceFloor?: boolean | undefined }): Layer.Layer<never> => {
        const hasScopes = !Record.isEmptyRecord(scopes);
        if (!hasScopes && options?.enforceFloor !== true) {
            return Layer.succeed(References.MinimumLogLevel, level);
        }
        const snapshot = hasScopes ? { ...scopes } : undefined;
        const allow = snapshot === undefined ? (entry: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(entry.logLevel, level) : (entry: Logger.Options<unknown>) => LogLevel.isGreaterThanOrEqualTo(entry.logLevel, resolveEntryFloor(entry, level, snapshot));
        const threshold = snapshot === undefined ? level : Array.min([level, ...Record.values(snapshot)], LogLevel.Order);
        return Layer.merge(
            Layer.succeed(References.MinimumLogLevel, threshold),
            Logger.CurrentLoggers.pipe(
                Effect.map((loggers) => filterLoggers(loggers, allow)),
                Layer.effect(Logger.CurrentLoggers),
            ),
        );
    };
    static readonly reloadable = Effect.fnUntraced(function* (
        options: {
            readonly level?: LogLevel.LogLevel | undefined;
            readonly scopes?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
            readonly floor?: LogLevel.LogLevel | undefined;
        } = {},
    ) {
        const state = MutableRef.make<FilterRules>({ level: options.level ?? References.MinimumLogLevel.defaultValue(), scopes: { ...options.scopes } });
        const loggers = yield* Logger.CurrentLoggers;
        const allow = (entry: Logger.Options<unknown>) => {
            const rules = MutableRef.get(state);
            return LogLevel.isGreaterThanOrEqualTo(entry.logLevel, Record.isEmptyRecord(rules.scopes) ? rules.level : resolveEntryFloor(entry, rules.level, rules.scopes));
        };
        return Layer.mergeAll(Layer.succeed(LogFilter, makeFilterService(state)), Layer.succeed(References.MinimumLogLevel, options.floor ?? 'All'), Layer.succeed(Logger.CurrentLoggers, filterLoggers(loggers, allow)));
    }, Layer.unwrap);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveScopeFloor = (name: string, minimum: LogLevel.LogLevel, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>): LogLevel.LogLevel => {
    if (name === '') {
        return minimum;
    }
    return Record.get(scopes, name).pipe(
        Option.getOrElse(() => {
            const dot = name.lastIndexOf('.');
            return dot <= 0 ? minimum : resolveScopeFloor(name.slice(0, dot), minimum, scopes);
        }),
    );
};

const resolveEntryFloor = (entry: Logger.Options<unknown>, minimum: LogLevel.LogLevel, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>): LogLevel.LogLevel => {
    const span = Context.getOrUndefined(entry.fiber.context, Tracer.ParentSpan);
    return span?._tag === 'Span' ? resolveScopeFloor(span.name, minimum, scopes) : minimum;
};

const filterLoggers = (loggers: ReadonlySet<Logger.Logger<unknown, unknown>>, allow: (entry: Logger.Options<unknown>) => boolean) => new Set(Iterable.map(loggers, (logger) => Logger.make((entry: Logger.Options<unknown>): unknown => (allow(entry) ? logger.log(entry) : undefined))));

const makeFilterService = (state: MutableRef.MutableRef<FilterRules>): LogFilter['Service'] => ({
    level: Effect.sync(() => MutableRef.get(state).level),
    scopes: Effect.sync(() => MutableRef.get(state).scopes),
    setLevel: (level) =>
        Effect.sync(() => {
            MutableRef.set(state, { ...MutableRef.get(state), level });
        }),
    setScopes: (scopes) =>
        Effect.sync(() => {
            MutableRef.set(state, { ...MutableRef.get(state), scopes: { ...scopes } });
        }),
    update: (rules) =>
        Effect.sync(() => {
            const current = MutableRef.get(state);
            MutableRef.set(state, { level: rules.level ?? current.level, scopes: rules.scopes === undefined ? current.scopes : { ...rules.scopes } });
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogFilter };
