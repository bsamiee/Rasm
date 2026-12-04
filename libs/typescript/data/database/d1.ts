import { D1Client } from '@effect/sql-d1';
import { Layer } from 'effect';
import { Engine } from '#/engine';
import { Sqlite } from '#/sqlite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { open: _open, ...dialect } = Sqlite;
const d1Engine = (config: Omit<D1Client.D1ClientConfig, keyof Engine['Service']['names']>, names: Engine['Service']['names'] = Engine.names.snake) =>
    Layer.effect(
        Engine,
        D1Client.D1Client.useSync((client) => ({ ...dialect, names, plan: Sqlite.plan(['_cf_*']), transactional: false, execute: client.batch, rows: { ...Sqlite.rows, atomic: client.batch } })),
    ).pipe(Layer.provideMerge(D1Client.layer({ ...config, ...names })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { d1Engine };
