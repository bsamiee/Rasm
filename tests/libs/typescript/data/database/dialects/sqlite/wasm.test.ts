import { readFile } from 'node:fs/promises';
import { assert, layer, vi } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteWasm } from '@rasm/database/dialects/sqlite/wasm';
import { Table } from '@rasm/database/schema/table';
import { Effect, Layer, Schema } from 'effect';
import { SqlClient } from 'effect/sql';
import { Store } from '#/reconciliation-cases';
import { Relational } from '#/relational-cases';

// --- [MODELS] --------------------------------------------------------------------------

const records = Table.make('records', { id: Schema.String, label: Schema.String });
const children = Table.make('children', { id: Schema.String, recordId: Schema.String }, { references: [{ columns: ['recordId'], table: records }] });
const searchable = Table.make('searchable', { id: Schema.Int, title: Schema.String }, { search: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const wasmFetch = Layer.effectDiscard(Effect.sync(() => vi.stubGlobal('fetch', (input: string | URL | Request) => readFile(new URL(new Request(input).url)).then((bytes) => new Response(bytes, { headers: { 'content-type': 'application/wasm' } })))));

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(SqliteWasm.memory.layer({}).pipe(Layer.provide(wasmFetch)), { buildPerTest: true, excludeTestServices: true })('sqlite-wasm', (it) => {
    Relational.bulk(it);

    it.effect(
        'enables foreign key enforcement in the WASM database',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([records, children]));
            const pragma = yield* sql`PRAGMA foreign_keys`;
            const orphan = yield* Effect.flip(Table.insert(children, [{ id: 'c1', recordId: 'missing' }]));
            assert.deepStrictEqual({ pragma, orphan: orphan._tag, stored: yield* Store.stored('children') }, { pragma: [{ foreignKeys: 1 }], orphan: 'SqlError', stored: [] });
        }),
    );

    it.effect(
        'refuses declared fulltext search because wa-sqlite lacks FTS5',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* Store.refusal([searchable]), [{ table: 'searchable', columns: ['title'], reason: { _tag: 'Unsupported', refusal: 'fulltext' } }]);
        }),
    );
});
