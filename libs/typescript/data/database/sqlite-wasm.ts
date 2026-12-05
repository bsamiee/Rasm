import { SqliteClient } from '@effect/sql-sqlite-wasm';
import type { Config } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteWasmConfig = Omit<SqliteClient.SqliteClientConfig, keyof Engine['Service']['names']>;
type SqliteWasmMemoryConfig = Omit<SqliteClient.SqliteClientMemoryConfig, keyof Engine['Service']['names']>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteWasm = {
    layer: (config: SqliteWasmConfig, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(SqliteClient.SqliteClient, SqliteClient.make({ ...config, ...names }), sqliteDialect(names, { streaming: false, fulltext: false })),
    layerConfig: (config: Config.Wrap<SqliteWasmConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => SqliteClient.make({ ...settings, ...names }), sqliteDialect(names, { streaming: false, fulltext: false })),
    layerMemory: (config: SqliteWasmMemoryConfig = {}, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(SqliteClient.SqliteClient, SqliteClient.makeMemory({ ...config, ...names }), sqliteDialect(names, { streaming: true, fulltext: false })),
    layerMemoryConfig: (config: Config.Wrap<SqliteWasmMemoryConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => SqliteClient.makeMemory({ ...settings, ...names }), sqliteDialect(names, { streaming: true, fulltext: false })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteWasm };
