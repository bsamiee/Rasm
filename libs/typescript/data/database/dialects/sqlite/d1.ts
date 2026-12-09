import { D1Client } from '@effect/sql-d1';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const D1 = Engine.driver(D1Client.D1Client, D1Client.make, (client) => sqliteDialect(client, { reserved: ['_cf_*'], transactional: false, batched: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { D1 };
