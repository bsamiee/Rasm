import { SqliteClient } from '@effect/sql-sqlite-wasm';
import { type Config, Effect } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteWasmConfig = Omit<SqliteClient.SqliteClientConfig, keyof Engine['Service']['names']>;
type SqliteWasmMemoryConfig = Omit<SqliteClient.SqliteClientMemoryConfig, keyof Engine['Service']['names']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const acquire = <C extends object>(make: (options: C & Engine['Service']['names']) => ReturnType<typeof SqliteClient.make>, config: C, names: Engine['Service']['names']) => make({ ...config, ...names }).pipe(Effect.tap((client) => client`PRAGMA foreign_keys = ON`));

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteWasm = {
    layer: (config: SqliteWasmConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, acquire(SqliteClient.make, config, names), sqliteDialect(names, { fulltext: false })),
    layerConfig: (config: Config.Wrap<SqliteWasmConfig>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => acquire(SqliteClient.make, settings, names), sqliteDialect(names, { fulltext: false })),
    layerMemory: (config: SqliteWasmMemoryConfig = {}, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, acquire(SqliteClient.makeMemory, config, names), sqliteDialect(names, { streaming: true, fulltext: false })),
    layerMemoryConfig: (config: Config.Wrap<SqliteWasmMemoryConfig>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => acquire(SqliteClient.makeMemory, settings, names), sqliteDialect(names, { streaming: true, fulltext: false })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteWasm };
