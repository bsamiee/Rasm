import { D1Client } from '@effect/sql-d1';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const D1 = Engine.driver(
    D1Client.D1Client,
    (config: D1Client.D1ClientConfig) => D1Client.make(config),
    (_, names) => sqliteDialect(names, { reserved: ['_cf_*'], transactional: false, batchAtomic: true }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { D1 };
