import { PgliteClient } from '@effect/sql-pglite';
import { pg_trgm } from '@electric-sql/pglite/contrib/pg_trgm';
import { unaccent } from '@electric-sql/pglite/contrib/unaccent';
import { type Config, DateTime, Option } from 'effect';
import { Engine } from '#/engine';
import { postgresDialect } from '#/postgres';

// --- [TYPES] ---------------------------------------------------------------------------

type StripNames<T> = T extends unknown ? Omit<T, 'transformJson' | keyof Engine['Service']['names']> : never;
type PgliteConfig = StripNames<PgliteClient.PgliteClientConfig>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const safeInt8 = { min: BigInt(Number.MIN_SAFE_INTEGER), max: BigInt(Number.MAX_SAFE_INTEGER) } as const;
const pgliteParsers = {
    16: (value: string) => (value === 't' ? 1 : 0),
    20: (value: string) => {
        const parsed = BigInt(value);
        return parsed >= safeInt8.min && parsed <= safeInt8.max ? Number(parsed) : parsed;
    },
    1184: (value: string) => {
        const normalized = value.replace(' ', 'T').replace(/(?<tz>[+-]\d{2})$/u, '$<tz>:00');
        return Option.getOrThrowWith(Option.map(DateTime.make(normalized), DateTime.formatIso), () => new RangeError(`Unsupported timestamptz value: ${value}`));
    },
    3802: (value: string) => value,
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const acquire = (config: PgliteConfig, names: Engine['Service']['names']) =>
    'liveClient' in config
        ? PgliteClient.make({ ...config, ...names, transformJson: false })
        : PgliteClient.make({
              ...config,
              ...names,
              transformJson: false,
              extensions: { pg_trgm, unaccent, ...config.extensions },
              parsers: { ...pgliteParsers, ...config.parsers },
          });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pglite = {
    layer: (config: PgliteConfig = {}, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(PgliteClient.PgliteClient, acquire(config, names), postgresDialect(names, { doSelect: false, batchAtomic: false, singleConnection: true })),
    layerConfig: (config: Config.Wrap<PgliteConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(PgliteClient.PgliteClient, config, (settings) => acquire(settings, names), postgresDialect(names, { doSelect: false, batchAtomic: false, singleConnection: true })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pglite };
