import { type DuckDBConnection, DuckDBDataChunk, DuckDBInstance, INTEGER } from '@duckdb/node-api';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Prng } from '@rasm/testing/bench/prng';
import { tableFromArrays } from 'apache-arrow';
import { Array, Effect, Equivalence, Number, Option, Schema } from 'effect';
import type { Bench } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BATCH_ROWS = 1024;
const COLUMN_TYPES = [INTEGER, INTEGER, INTEGER, INTEGER];
const IntColumn = Schema.Array(Schema.Int);
const decodeColumns = Schema.decodeUnknownSync(Schema.Tuple([IntColumn, IntColumn, IntColumn, IntColumn]));
const decodeTotals = Schema.decodeUnknownSync(Schema.Tuple([Schema.Tuple([Schema.Int, Schema.Int, Schema.Int])]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeArrow = (columns: readonly [readonly number[], readonly number[], readonly number[], readonly number[]]) => {
    const [id, category, level, area] = columns;
    return tableFromArrays({ id: Int32Array.from(id), category: Int32Array.from(category), level: Int32Array.from(level), area: Int32Array.from(area) });
};

const arrowColumns = (table: ReturnType<typeof makeArrow>) => [table.getChild('id'), table.getChild('category'), table.getChild('level'), table.getChild('area')].map((column) => Option.getOrThrow(Option.fromNullishOr(column)));

const useResult = <A>(connection: DuckDBConnection, statement: string, read: (result: Effect.Success<ReturnType<typeof fetchResult>>) => Effect.Effect<A>) => Effect.acquireRelease(fetchResult(connection, statement), (result) => Effect.sync(() => result.closeSync())).pipe(Effect.flatMap(read), Effect.scoped);

const fetchResult = (connection: DuckDBConnection, statement: string) => Effect.promise(() => connection.run(statement));

const execute = (connection: DuckDBConnection, statement: string) => useResult(connection, statement, () => Effect.void);

const appendArrow = Effect.fnUntraced(function* (connection: DuckDBConnection, name: string, data: ReturnType<typeof makeArrow>) {
    yield* execute(connection, `TRUNCATE TABLE ${name}`);
    const columns = arrowColumns(data);
    const appender = yield* Effect.acquireRelease(
        Effect.promise(() => connection.createAppender(name)),
        (held) => Effect.sync(() => held.closeSync()),
    );
    const chunk = DuckDBDataChunk.create(COLUMN_TYPES);
    yield* Effect.forEach(
        Array.makeBy(Math.ceil(data.numRows / BATCH_ROWS), (index) => index * BATCH_ROWS),
        (offset) =>
            Effect.sync(() => {
                chunk.setColumns(columns.map((column) => Array.fromIterable(column.slice(offset, Math.min(data.numRows, offset + BATCH_ROWS)))));
                appender.appendDataChunk(chunk);
            }),
        { discard: true },
    );
    yield* Effect.sync(() => appender.flushSync());
    return yield* useResult(connection, `SELECT count(*)::DOUBLE, sum(id)::DOUBLE, sum(area)::DOUBLE FROM ${name}`, (result) =>
        Effect.map(
            Effect.promise(() => result.getRows()),
            (rows) => Array.headNonEmpty(decodeTotals(rows)),
        ),
    );
}, Effect.scoped);

const scanArrow = (connection: DuckDBConnection, name: string) =>
    useResult(connection, `SELECT id, category, level, area FROM ${name} WHERE category IN (0, 5) AND level BETWEEN 5 AND 15 ORDER BY id`, (result) =>
        Effect.map(
            Effect.promise(() => result.getColumns()),
            (columns) => makeArrow(decodeColumns(columns)),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const duckdb = Effect.fnUntraced(function* (bench: Bench) {
    const instance = yield* Effect.acquireRelease(
        Effect.promise(() => DuckDBInstance.create(':memory:', { threads: '1' })),
        (held) => Effect.sync(() => held.closeSync()),
    );
    const connection = yield* Effect.acquireRelease(
        Effect.promise(() => instance.connect()),
        (held) => Effect.sync(() => held.closeSync()),
    );
    const cases = yield* Effect.forEach([10_000, 100_000], (count) =>
        Effect.gen(function* () {
            const name = `elements_${count}`;
            const rng = Prng.lcg(count);
            const ids = Array.makeBy(count, (index) => index);
            const data = makeArrow([ids, ids.map((id) => id % 8), ids.map((id) => Math.floor(id / 8) % 32), ids.map(() => rng.nextInt(1000, 100_000))]);
            yield* execute(connection, `CREATE TABLE ${name} (id INTEGER, category INTEGER, level INTEGER, area INTEGER)`);
            const [id, category, level, area] = decodeColumns(arrowColumns(data).map((column) => Array.fromIterable(column)));
            const expected = [count, Number.sumAll(id), Number.sumAll(area)];
            const indices = Array.filter(id, (index) => [0, 5].includes(Array.getUnsafe(category, index)) && Array.getUnsafe(level, index) >= 5 && Array.getUnsafe(level, index) <= 15);
            const selected = [id, category, level, area].map((column) => indices.map((index) => Array.getUnsafe(column, index)));
            return { name, count, data, expected, selected };
        }),
    );
    const validate = Effect.forEach(
        cases,
        ({ name, count, data, expected, selected }) =>
            Effect.gen(function* () {
                const inserted = yield* appendArrow(connection, name, data);
                const scanned = yield* scanArrow(connection, name);
                Oracle.verify(`duckdb.append.${count}`, Equivalence.Array(Equivalence.Number)(inserted, expected));
                Oracle.verify(`duckdb.arrow-scan.${count}`, scanned.numRows === selected[0]?.length && Equivalence.Array(Equivalence.Array(Equivalence.Number))(decodeColumns(arrowColumns(scanned).map((column) => Array.fromIterable(column))), selected));
            }),
        { discard: true },
    );
    yield* validate;
    const run = Effect.runPromiseWith(yield* Effect.context<never>());
    const registrations = cases.map(({ name, count, data, expected, selected }) => [
        BenchmarkCase.async(bench, `duckdb.replace+append+audit ${count} Arrow rows`, {
            work: () => run(appendArrow(connection, name, data)),
            validate: (inserted) => Equivalence.Array(Equivalence.Number)(inserted, expected),
            fingerprint: (inserted) => inserted,
        }),
        BenchmarkCase.async(bench, `duckdb.scan+Arrow ${count} source rows`, {
            work: () => run(scanArrow(connection, name)),
            validate: (table) => table.numRows === selected[0]?.length && Equivalence.Array(Equivalence.Array(Equivalence.Number))(decodeColumns(arrowColumns(table).map((column) => Array.fromIterable(column))), selected),
            fingerprint: (table) => [table.numRows, ...arrowColumns(table).map((column) => column.toArray())],
        }),
    ]);
    const results = yield* Effect.promise(() => bench.compare(...registrations.flat()));
    Array.zip(Array.getUnsafe(registrations, 0), Array.getUnsafe(registrations, registrations.length - 1)).forEach((pair) => Oracle.scale(results, pair));
    yield* validate;
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { duckdb };
