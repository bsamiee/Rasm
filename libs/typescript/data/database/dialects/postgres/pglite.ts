import { PgliteClient } from '@effect/sql-pglite';
import { type QueryOptions, types } from '@electric-sql/pglite';
import { pg_trgm } from '@electric-sql/pglite/contrib/pg_trgm';
import { unaccent } from '@electric-sql/pglite/contrib/unaccent';
import { DateTime, Function, Match, Number, Option, Predicate, Record, Schema } from 'effect';
import { postgresDialect } from '#/dialects/postgres/dialect';
import { Engine } from '#/engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const timestamptz = /^(?<year>\d{4,})-(?<month>\d{2})-(?<day>\d{2}) (?<hour>\d{2}):(?<minute>\d{2}):(?<second>\d{2})(?:\.(?<millisecond>\d{1,3})\d*)?(?<sign>[+-])(?<offsetHours>\d{2})(?::(?<offsetMinutes>\d{2})(?::(?<offsetSeconds>\d{2}))?)?(?<era> BC)?$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Timestamptz = Schema.Struct({
    year: Schema.FiniteFromString,
    month: Schema.FiniteFromString,
    day: Schema.FiniteFromString,
    hour: Schema.FiniteFromString,
    minute: Schema.FiniteFromString,
    second: Schema.FiniteFromString,
    millisecond: Schema.FiniteFromString,
    sign: Schema.Literals(['+', '-']),
    offsetHours: Schema.FiniteFromString,
    offsetMinutes: Schema.optional(Schema.FiniteFromString),
    offsetSeconds: Schema.optional(Schema.FiniteFromString),
    era: Schema.optional(Schema.Literal(' BC')),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsers = {
    [types.BOOL]: (value: string) => (value === 't' ? 1 : 0),
    [types.INT8]: types.types.bigint.parse,
    [types.TIMESTAMPTZ]: (value: string) =>
        Option.fromNullishOr(timestamptz.exec(value)?.groups).pipe(
            Option.flatMap((groups) => Schema.decodeUnknownOption(Timestamptz)({ ...groups, millisecond: (groups['millisecond'] ?? '0').padEnd(3, '0') })),
            Option.flatMap(({ year, era, sign, offsetHours, offsetMinutes = 0, offsetSeconds = 0, ...parts }) =>
                Option.map(DateTime.make({ ...parts, year: era === undefined ? year : 1 - year }), DateTime.subtract(Record.map({ hours: offsetHours, minutes: offsetMinutes, seconds: offsetSeconds }, Number.multiply(sign === '+' ? 1 : -1)))),
            ),
            Option.map(DateTime.formatIso),
            Option.getOrThrowWith(() => new RangeError(`Unsupported timestamptz value: ${value}`)),
        ),
    [types.JSONB]: Function.identity<string>,
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pglite = Engine.driver(
    PgliteClient.PgliteClient,
    (config: PgliteClient.PgliteClientConfig.Create | PgliteClient.PgliteClientConfig.Live) =>
        'liveClient' in config
            ? PgliteClient.fromClient({
                  ...config,
                  transformJson: false,
                  liveClient: new Proxy(config.liveClient, {
                      get: (target, property) =>
                          Match.value<unknown>(Reflect.get(target, property, target)).pipe(
                              Match.when(
                                  () => property === 'query',
                                  () =>
                                      <T>(sql: string, params?: unknown[], options?: QueryOptions) =>
                                          target.query<T>(sql, params, { ...options, parsers: { ...options?.parsers, ...parsers } }),
                              ),
                              Match.when(Predicate.isFunction, (method): unknown => method.bind(target)),
                              Match.orElse(Function.identity),
                          ),
                  }),
              })
            : PgliteClient.make({ ...config, transformJson: false, extensions: { pg_trgm, unaccent, ...config.extensions }, parsers: { ...config.parsers, ...parsers } }),
    (client) => postgresDialect(client, { batched: false, singleConnection: true }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pglite };
