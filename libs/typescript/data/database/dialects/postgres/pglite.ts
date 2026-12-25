import { PgliteClient } from '@effect/sql-pglite';
import { type QueryOptions, types } from '@electric-sql/pglite';
import { pg_trgm } from '@electric-sql/pglite/contrib/pg_trgm';
import { unaccent } from '@electric-sql/pglite/contrib/unaccent';
import { DateTime, Function, Match, Option, Predicate } from 'effect';
import parseTimestamptz from 'postgres-date';
import { postgresDialect } from '#/dialects/postgres/dialect';
import { SqlDialect } from '#/sql-dialect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsers = {
    [types.BOOL]: (value: string) => Number(types.types.boolean.parse(value)),
    [types.INT8]: types.types.bigint.parse,
    [types.TIMESTAMPTZ]: (value: string) =>
        Option.liftPredicate(parseTimestamptz(value), Predicate.isDate).pipe(
            Option.flatMap(DateTime.make),
            Option.map(DateTime.formatIso),
            Option.getOrThrowWith(() => new RangeError(`Unsupported timestamptz value: ${value}`)),
        ),
    [types.JSONB]: Function.identity<string>,
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pglite = SqlDialect.driver(
    PgliteClient.PgliteClient,
    (config: PgliteClient.PgliteClientConfig.Create | PgliteClient.PgliteClientConfig.Live) =>
        'liveClient' in config
            ? PgliteClient.fromClient({
                  ...config,
                  transformJson: false,
                  liveClient: new Proxy(config.liveClient, {
                      get: (target, property): unknown => {
                          const value: unknown = Reflect.get(target, property, target);
                          return property === 'query'
                              ? <T>(sql: string, params?: unknown[], options?: QueryOptions) => target.query<T>(sql, params, { ...options, parsers: { ...options?.parsers, ...parsers } })
                              : Match.value(value).pipe(
                                    Match.when(Predicate.isFunction, (method): unknown => method.bind(target)),
                                    Match.orElse(Function.identity),
                                );
                      },
                  }),
              })
            : PgliteClient.make({ ...config, transformJson: false, extensions: { pg_trgm, unaccent, ...config.extensions }, parsers: { ...config.parsers, ...parsers } }),
    (client) => postgresDialect(client, { batched: false, singleConnection: true }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pglite };
