import { SqliteClient } from '@effect/sql-sqlite-wasm';
import { type Config, Effect } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteWasmConfig = Omit<SqliteClient.SqliteClientConfig, keyof Engine['Service']['names']>;
type SqliteWasmMemoryConfig = Omit<SqliteClient.SqliteClientMemoryConfig, keyof Engine['Service']['names']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = (config: SqliteWasmConfig, names: Engine['Service']['names']) => SqliteClient.make({ ...config, ...names }).pipe(Effect.tap((client) => client`PRAGMA foreign_keys = ON`));
const openMemory = (config: SqliteWasmMemoryConfig, names: Engine['Service']['names']) => SqliteClient.makeMemory({ ...config, ...names }).pipe(Effect.tap((client) => client`PRAGMA foreign_keys = ON`));

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteWasm = {
    layer: (config: SqliteWasmConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, open(config, names), sqliteDialect(names, { streaming: false, fulltext: false })),
    layerConfig: (config: Config.Wrap<SqliteWasmConfig>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => open(settings, names), sqliteDialect(names, { streaming: false, fulltext: false })),
    layerMemory: (config: SqliteWasmMemoryConfig = {}, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, openMemory(config, names), sqliteDialect(names, { streaming: true, fulltext: false })),
    layerMemoryConfig: (config: Config.Wrap<SqliteWasmMemoryConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => openMemory(settings, names), sqliteDialect(names, { streaming: true, fulltext: false })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteWasm };
