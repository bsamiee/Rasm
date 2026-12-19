import { readFile } from 'node:fs/promises';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Catalog } from '@rasm/database/catalog';
import { SqliteWasm } from '@rasm/database/dialects/sqlite/wasm';
import { ReconciliationError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import { Effect, Layer, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const records = Table.make('records', { id: Schema.String, label: Schema.String });
const children = Table.make('children', { id: Schema.String, recordId: Schema.String }, { references: [{ columns: ['recordId'], table: records }] });
const searchable = Table.make('searchable', { id: Schema.Int, title: Schema.String }, { search: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } });

// --- [TESTS] ---------------------------------------------------------------------------

layer(SqliteWasm.memory.layer({}).pipe(Layer.provide(Layer.effectDiscard(Effect.sync(() => vi.stubGlobal('fetch', (input: string | URL | Request) => readFile(new URL(new Request(input).url)).then((bytes) => new Response(bytes, { headers: { 'content-type': 'application/wasm' } }))))))), {
    buildPerTest: true,
    excludeTestServices: true,
})('SQLite in WebAssembly', (it) => {
    it.effect(
        'keeps the child with a matching parent when it refuses a child whose parent is missing',
        Effect.fnUntraced(function* () {
            yield* Catalog.reconcile(Catalog.make({ tables: [records, children] }));
            const linked = { id: 'c2', recordId: 'held' };
            yield* Table.insert(records, [{ id: 'held', label: 'Parent' }]);
            const orphan = yield* Effect.flip(Table.insert(children, [{ id: 'c1', recordId: 'missing' }]));
            yield* Table.insert(children, [linked]);
            assert.deepStrictEqual({ orphan: orphan._tag, stored: yield* Table.select(children) }, { orphan: 'SqlError', stored: [linked] });
        }),
    );

    it.effect(
        'refuses declared text search, as wa-sqlite builds without FTS5',
        Effect.fnUntraced(function* () {
            const refused = yield* Effect.flip(Catalog.reconcile(Catalog.make({ tables: [searchable] })));
            assertInstanceOf(refused, ReconciliationError);
            assert.deepStrictEqual(refused.findings, [{ table: 'searchable', columns: ['title'], reason: { _tag: 'Unsupported', refusal: 'fulltext' } }]);
        }),
    );
});
