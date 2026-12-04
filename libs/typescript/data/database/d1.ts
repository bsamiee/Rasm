import { D1Client } from '@effect/sql-d1';
import { Config, Effect, Struct } from 'effect';
import { Engine } from '#/engine';
import { Sqlite } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type D1Config = Omit<D1Client.D1ClientConfig, keyof Engine['Service']['names']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const dialect = (names: Engine['Service']['names']): Engine['Service'] => ({
    ...Struct.omit(Sqlite, ['open']),
    names,
    plan: Sqlite.plan(['_cf_*']),
    transactional: false,
    execute: Engine.batch,
    rows: { ...Sqlite.rows, atomic: Engine.batch },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const D1 = {
    layer: (config: D1Config, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(D1Client.D1Client, D1Client.make({ ...config, ...names }), () => dialect(names)),
    layerConfig: (config: Config.Wrap<D1Config>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(D1Client.D1Client, Config.unwrap(config).pipe(Effect.flatMap((settings) => D1Client.make({ ...settings, ...names }))), () => dialect(names)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { D1 };
