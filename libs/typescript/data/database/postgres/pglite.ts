import { PgliteClient } from '@effect/sql-pglite';
import { type QueryOptions, types } from '@electric-sql/pglite';
import { pg_trgm } from '@electric-sql/pglite/contrib/pg_trgm';
import { unaccent } from '@electric-sql/pglite/contrib/unaccent';
import { Config, DateTime, Effect, Function, Number, Option, Predicate } from 'effect';
import { Engine } from '#/engine';
import { postgresDialect } from '#/postgres/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type PgliteCreateConfig = Omit<PgliteClient.PgliteClientConfig.Create, 'transformJson' | keyof Engine['Service']['names']>;
type PgliteLiveConfig = Omit<PgliteClient.PgliteClientConfig.Live, 'transformJson' | keyof Engine['Service']['names']>;
type PgliteConfig = PgliteCreateConfig | PgliteLiveConfig;

// --- [CONSTANTS] -----------------------------------------------------------------------

const timestamptzPattern = /^(?<year>\d{4,})(?<date>-\d{2}-\d{2}) (?<time>\d{2}:\d{2}:\d{2}(?:\.\d+)?)(?<sign>[+-])(?<tzHour>\d{2})(?::(?<tzMinute>\d{2})(?::(?<tzSecond>\d{2}))?)?(?<bc> BC)?$/u;
const dialectOptions = { batchAtomic: false, singleConnection: true } as const;
const isoYearRange = { minimum: 0, maximum: 9999 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseTimestampGroups = (groups: Record<string, string | undefined> | undefined): Option.Option<number> =>
    Option.fromUndefinedOr(groups).pipe(
        Option.flatMap(({ year: rawYear, date, time, sign, tzHour, tzMinute, tzSecond, bc }) =>
            Option.all([Option.fromUndefinedOr(rawYear), Option.fromUndefinedOr(date), Option.fromUndefinedOr(time), Option.fromUndefinedOr(sign), Option.fromUndefinedOr(tzHour)]).pipe(
                Option.flatMap(([yearText, datePart, timePart, signPart, tzHourPart]) => {
                    const year = bc === undefined ? globalThis.Number(yearText) : 1 - globalThis.Number(yearText);
                    const yearSign = year < 0 ? '-' : '+';
                    const isoYear = Number.between(isoYearRange)(year) ? String(year).padStart(4, '0') : `${yearSign}${String(Math.abs(year)).padStart(6, '0')}`;
                    const tzSign = signPart === '+' ? 1 : -1;
                    const tzShift = tzSecond === undefined ? 0 : tzSign * globalThis.Number(tzSecond) * 1000;
                    return Option.map(DateTime.make(`${isoYear}${datePart}T${timePart}${signPart}${tzHourPart}:${tzMinute ?? '00'}`), (base) => base.epochMilliseconds - tzShift);
                }),
            ),
        ),
    );

const parsers = {
    [types.BOOL]: (value: string) => (value === 't' ? 1 : 0),
    [types.INT8]: types.types.bigint.parse,
    [types.TIMESTAMPTZ]: (value: string) =>
        Option.fromNullOr(timestamptzPattern.exec(value)).pipe(
            Option.flatMap(({ groups }) => parseTimestampGroups(groups)),
            Option.flatMap(DateTime.make),
            Option.map(DateTime.formatIso),
            Option.match({
                onSome: Function.identity,
                onNone: () => {
                    throw new RangeError(`Unsupported timestamptz value: ${value}`);
                },
            }),
        ),
    [types.JSONB]: Function.identity<string>,
} as const;
const acquire = (config: PgliteConfig, names: Engine['Service']['names']) =>
    'liveClient' in config
        ? PgliteClient.fromClient({
              ...config,
              ...names,
              transformJson: false,
              liveClient: new Proxy(config.liveClient, {
                  get(target, property) {
                      const bindMethod = () => {
                          const value: unknown = Reflect.get(target, property, target);
                          return Predicate.isFunction(value) ? (...args: readonly unknown[]): unknown => Reflect.apply(value, target, args) : value;
                      };
                      return property === 'query' ? <T>(sql: string, params?: unknown[], options?: QueryOptions) => target.query<T>(sql, params, { ...options, parsers: { ...options?.parsers, ...parsers } }) : bindMethod();
                  },
              }),
          })
        : PgliteClient.make({
              ...config,
              ...names,
              transformJson: false,
              extensions: { pg_trgm, unaccent, ...config.extensions },
              parsers: { ...config.parsers, ...parsers },
          });

const unwrapWrappedConfig = (config: Config.Wrap<PgliteCreateConfig> | Config.Wrap<PgliteLiveConfig>): Config.Config<PgliteConfig> => ('liveClient' in config ? Config.unwrap<PgliteLiveConfig>(config) : Config.unwrap<PgliteCreateConfig>(config));

const unwrapConfig = (config: Config.Wrap<PgliteCreateConfig> | Config.Wrap<PgliteLiveConfig> | Config.Config<PgliteConfig>): Config.Config<PgliteConfig> => (Config.isConfig(config) ? config : unwrapWrappedConfig(config));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pglite = {
    layer: (config: PgliteConfig = {}, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(PgliteClient.PgliteClient, acquire(config, names), postgresDialect(names, dialectOptions)),
    layerConfig: (config: Config.Wrap<PgliteCreateConfig> | Config.Wrap<PgliteLiveConfig> | Config.Config<PgliteConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(
            PgliteClient.PgliteClient,
            Effect.flatMap(unwrapConfig(config), (settings) => acquire(settings, names)),
            postgresDialect(names, dialectOptions),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pglite };
