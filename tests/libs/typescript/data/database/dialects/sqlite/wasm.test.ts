import { readFile } from 'node:fs/promises';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Database } from '@rasm/database/database';
import { SqliteWasm } from '@rasm/database/dialects/sqlite/wasm';
import { DatabaseError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import { Effect, Layer, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const records = Table.make('records', { id: Schema.String, label: Schema.String });
const children = Table.make('children', { id: Schema.String, recordId: Schema.String }, { references: [{ columns: ['recordId'], table: records }] });
const searchable = Table.make('searchable', { id: Schema.Int, title: Schema.String }, { fulltext: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } });

// --- [TESTS] ---------------------------------------------------------------------------

layer(SqliteWasm.layerMemory({}).pipe(Layer.provide(Layer.effectDiscard(Effect.sync(() => vi.stubGlobal('fetch', (input: string | URL | Request) => readFile(new URL(new Request(input).url)).then((bytes) => new Response(bytes, { headers: { 'content-type': 'application/wasm' } }))))))), {
    buildPerTest: true,
    excludeTestServices: true,
})('SQLite in WebAssembly', (it) => {
    it.effect(
        'keeps the child with a matching parent when it refuses a child whose parent is missing',
        Effect.fnUntraced(function* () {
            yield* Database.make({ tables: [records, children] }).reconcile();
            const linked = { id: 'c2', recordId: 'held' };
            yield* records.insert([{ id: 'held', label: 'Parent' }]);
            const orphan = yield* Effect.flip(children.insert([{ id: 'c1', recordId: 'missing' }]));
            yield* children.insert([linked]);
            assert.deepStrictEqual({ orphan: orphan._tag, stored: yield* children.select() }, { orphan: 'SqlError', stored: [linked] });
        }),
    );

    it.effect(
        'refuses declared text search, as wa-sqlite builds without FTS5',
        Effect.fnUntraced(function* () {
            const refused = yield* Effect.flip(Database.make({ tables: [searchable] }).reconcile());
            assertInstanceOf(refused, DatabaseError);
            assert.deepStrictEqual(refused.reason.findings.map(Struct.omit(['detail'])), [{ table: 'searchable', columns: ['title'], option: 'fulltext' }]);
        }),
    );
});
