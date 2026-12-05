import { D1Client } from '@effect/sql-d1';
import type { Config } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type D1Config = Omit<D1Client.D1ClientConfig, keyof Engine['Service']['names']>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const dialectOptions = { reserved: ['_cf_*'], transactional: false, batchAtomic: true } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const D1 = {
    layer: (config: D1Config, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(D1Client.D1Client, D1Client.make({ ...config, ...names }), sqliteDialect(names, dialectOptions)),
    layerConfig: (config: Config.Wrap<D1Config>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(D1Client.D1Client, config, (settings) => D1Client.make({ ...settings, ...names }), sqliteDialect(names, dialectOptions)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { D1 };
