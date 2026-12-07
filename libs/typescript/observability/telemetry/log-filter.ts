import { Array, Context, Effect, Layer, Logger, LogLevel, MutableRef, Option, Predicate, Record, References, Schema, SchemaGetter, SchemaTransformation, String, Tracer } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Level = Schema.Trim.pipe(
    Schema.decode(SchemaTransformation.toLowerCase()),
    Schema.decodeTo(Schema.Literals(['all', 'trace', 'debug', 'info', 'notice', 'warn', 'warning', 'error', 'fatal', 'critical', 'none']).transform(['All', 'Trace', 'Debug', 'Info', 'Info', 'Warn', 'Warn', 'Error', 'Fatal', 'Fatal', 'None'])),
);
const ScopeName = Schema.Trim.check(Schema.isNonEmpty(), Schema.isPattern(/^[^=,]+$/u));
const Scope = Schema.String.pipe(
    Schema.decodeTo(Schema.Array(Schema.String), {
        decode: SchemaGetter.split({ separator: '=' }),
        encode: SchemaGetter.transform((entry) => entry.join('=')),
    }),
    Schema.decodeTo(Schema.Tuple([ScopeName, Level])),
);
const ScopeEntries = Schema.Array(Scope).pipe(
    Schema.decodeTo(Schema.Record(Schema.String, Schema.Literals(LogLevel.values)), {
        decode: SchemaGetter.transform(Record.fromEntries),
        encode: SchemaGetter.transform(Record.toEntries),
    }),
);
const ScopeList = Schema.String.pipe(
    Schema.decodeTo(Schema.Array(Schema.String), {
        decode: SchemaGetter.split().pipe(SchemaGetter.map((entries) => entries.map(String.trim).filter(String.isNonEmpty))),
        encode: SchemaGetter.transform((entries) => entries.join(',')),
    }),
    Schema.decodeTo(ScopeEntries),
);
const Scopes = Schema.Union([ScopeList, ScopeEntries, Schema.Record(ScopeName, Level)]);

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
    // --- [SCHEMAS]

    static readonly Level = Level;
    static readonly Scopes = Scopes;

    // --- [LAYERS]

    static readonly layer = (options?: { readonly level?: LogLevel.LogLevel | undefined; readonly scopes?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined; readonly enforceFloor?: boolean | undefined }): Layer.Layer<never> => {
        const scopes = options?.scopes ?? {};
        const hasScopes = !Record.isEmptyRecord(scopes);
        const simple = options?.level === undefined ? Layer.empty : Layer.succeed(References.MinimumLogLevel, options.level);
        return !hasScopes && options?.enforceFloor !== true
            ? simple
            : Layer.unwrap(
                  Effect.gen(function* () {
                      const level = options?.level ?? (yield* References.MinimumLogLevel);
                      const snapshot = hasScopes ? { ...scopes } : {};
                      const threshold = hasScopes ? Array.min([level, ...Record.values(snapshot)], LogLevel.Order) : level;
                      const loggers = yield* Logger.CurrentLoggers;
                      return Layer.merge(
                          Layer.succeed(References.MinimumLogLevel, threshold),
                          Layer.succeed(
                              Logger.CurrentLoggers,
                              filterLoggers(loggers, (entry) => allowsEntry(entry, level, snapshot)),
                          ),
                      );
                  }),
              );
    };

    static readonly reloadable = (options?: { readonly level?: LogLevel.LogLevel | undefined; readonly scopes?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined; readonly floor?: LogLevel.LogLevel | undefined }): Layer.Layer<LogFilter> =>
        Layer.unwrap(
            Effect.gen(function* () {
                const level = options?.level ?? (yield* References.MinimumLogLevel);
                const state = MutableRef.make<{ readonly level: LogLevel.LogLevel; readonly scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel> }>({ level, scopes: { ...options?.scopes } });
                const loggers = yield* Logger.CurrentLoggers;
                const update: LogFilter['Service']['update'] = (rules) => {
                    const nextScopes = rules.scopes === undefined ? undefined : { ...rules.scopes };
                    return Effect.sync(() => {
                        const current = MutableRef.get(state);
                        MutableRef.set(state, { level: rules.level ?? current.level, scopes: nextScopes ?? current.scopes });
                    });
                };
                const service: LogFilter['Service'] = {
                    level: Effect.sync(() => MutableRef.get(state).level),
                    scopes: Effect.sync(() => ({ ...MutableRef.get(state).scopes })),
                    setLevel: (next) => update({ level: next }),
                    setScopes: (next) => update({ scopes: next }),
                    update,
                };
                return Layer.mergeAll(
                    Layer.succeed(LogFilter, service),
                    Layer.succeed(References.MinimumLogLevel, options?.floor ?? 'All'),
                    Layer.succeed(
                        Logger.CurrentLoggers,
                        filterLoggers(loggers, (entry) => {
                            const rules = MutableRef.get(state);
                            return allowsEntry(entry, rules.level, rules.scopes);
                        }),
                    ),
                );
            }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const matchScope = (name: string, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>): Option.Option<LogLevel.LogLevel> => {
    const matched = name === '' ? Option.none<LogLevel.LogLevel>() : Record.get(scopes, name);
    return Option.orElse(matched, () => {
        const dot = name.lastIndexOf('.');
        return dot <= 0 ? Option.none() : matchScope(name.slice(0, dot), scopes);
    });
};

const matchSpan = (span: Tracer.AnySpan | undefined, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>): Option.Option<LogLevel.LogLevel> => (span?._tag === 'Span' ? Option.orElse(matchScope(span.name, scopes), () => matchSpan(Option.getOrUndefined(span.parent), scopes)) : Option.none());

const allowsEntry = (entry: Logger.Options<unknown>, minimum: LogLevel.LogLevel, scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel>): boolean => {
    const floor = Record.isEmptyRecord(scopes)
        ? minimum
        : Record.get(entry.fiber.getRef(References.CurrentLogAnnotations), 'scope').pipe(
              Option.filter(Predicate.isString),
              Option.flatMap((name) => matchScope(name, scopes)),
              Option.orElse(() => matchSpan(Context.getOrUndefined(entry.fiber.context, Tracer.ParentSpan), scopes)),
              Option.getOrElse(() => minimum),
          );
    return LogLevel.isGreaterThanOrEqualTo(entry.logLevel, floor);
};

const filterLoggers = (loggers: ReadonlySet<Logger.Logger<unknown, unknown>>, allow: (entry: Logger.Options<unknown>) => boolean) => new Set(loggers.values().map((logger) => Logger.make((entry: Logger.Options<unknown>): unknown => (allow(entry) ? logger.log(entry) : undefined))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogFilter };
