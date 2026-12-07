import { Array, Context, Effect, Layer, Logger, LogLevel, Match, MutableRef, Option, Predicate, Record, References, Schema, SchemaGetter, SchemaTransformation, String, Tracer, Tuple } from 'effect';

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

    static readonly layer = ({ level, scopes = {}, enforceFloor = false }: { readonly level?: LogLevel.LogLevel | undefined; readonly scopes?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined; readonly enforceFloor?: boolean | undefined } = {}): Layer.Layer<never> =>
        Match.value({ level, filtered: enforceFloor || !Record.isEmptyRecord(scopes) }).pipe(
            Match.when({ filtered: true }, () =>
                Effect.gen(function* () {
                    const rules = { level: level ?? (yield* References.MinimumLogLevel), scopes };
                    const loggers = yield* Logger.CurrentLoggers;
                    return Layer.merge(
                        Layer.succeed(References.MinimumLogLevel, Array.min([rules.level, ...Record.values(scopes)], LogLevel.Order)),
                        Layer.succeed(
                            Logger.CurrentLoggers,
                            filterLoggers(loggers, (entry) => allowsEntry(entry, rules)),
                        ),
                    );
                }).pipe(Layer.unwrap),
            ),
            Match.when({ level: Match.defined }, (defined) => Layer.succeed(References.MinimumLogLevel, defined.level)),
            Match.orElse(() => Layer.empty),
        );

    static readonly reloadable = ({ level, scopes = {}, floor = 'All' }: { readonly level?: LogLevel.LogLevel | undefined; readonly scopes?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined; readonly floor?: LogLevel.LogLevel | undefined } = {}): Layer.Layer<LogFilter> =>
        Effect.gen(function* () {
            const state = MutableRef.make({ level: level ?? (yield* References.MinimumLogLevel), scopes });
            const loggers = yield* Logger.CurrentLoggers;
            const update: LogFilter['Service']['update'] = (rules) =>
                Effect.sync(() => {
                    MutableRef.update(state, (current) => ({ level: rules.level ?? current.level, scopes: rules.scopes ?? current.scopes }));
                });
            return Layer.mergeAll(
                Layer.succeed(LogFilter, {
                    level: Effect.sync(() => MutableRef.get(state).level),
                    scopes: Effect.sync(() => MutableRef.get(state).scopes),
                    setLevel: (next) => update({ level: next }),
                    setScopes: (next) => update({ scopes: next }),
                    update,
                }),
                Layer.succeed(References.MinimumLogLevel, floor),
                Layer.succeed(
                    Logger.CurrentLoggers,
                    filterLoggers(loggers, (entry) => allowsEntry(entry, MutableRef.get(state))),
                ),
            );
        }).pipe(Layer.unwrap);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scopePrefixes = (name: string) => {
    const segments = name.split('.');
    return Array.makeBy(segments.length, (index) => segments.slice(0, segments.length - index).join('.')).filter(String.isNonEmpty);
};

const allowsEntry = ({ fiber, logLevel }: Logger.Options<unknown>, { level, scopes }: { readonly level: LogLevel.LogLevel; readonly scopes: Record.ReadonlyRecord<string, LogLevel.LogLevel> }) =>
    LogLevel.isGreaterThanOrEqualTo(
        logLevel,
        Option.liftPredicate(scopes, Predicate.not(Record.isEmptyRecord)).pipe(
            Option.flatMap((rules) =>
                Option.firstSomeOf(
                    [
                        ...Record.get(fiber.getRef(References.CurrentLogAnnotations), 'scope').pipe(Option.filter(Predicate.isString), Option.toArray),
                        ...Array.unfold(
                            Context.getOption(fiber.context, Tracer.ParentSpan),
                            Option.flatMap((span) => Option.liftPredicate(span, (current) => current._tag === 'Span').pipe(Option.map((current) => Tuple.make(current.name, current.parent)))),
                        ),
                    ]
                        .flatMap(scopePrefixes)
                        .map((prefix) => Record.get(rules, prefix)),
                ),
            ),
            Option.getOrElse(() => level),
        ),
    );

const filterLoggers = (loggers: ReadonlySet<Logger.Logger<unknown, unknown>>, allow: (entry: Logger.Options<unknown>) => boolean) =>
    new Set(
        loggers.values().map((logger) =>
            Logger.make((entry: Logger.Options<unknown>) => {
                Array.of(entry)
                    .filter(allow)
                    .forEach((allowed) => {
                        logger.log(allowed);
                    });
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogFilter };
