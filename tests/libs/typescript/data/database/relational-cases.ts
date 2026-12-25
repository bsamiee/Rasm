import { assert, type Vitest } from '@effect/vitest';
import { assertEquals, assertInstanceOf } from '@effect/vitest/utils';
import { Database } from '@rasm/database/database';
import { DatabaseError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import type { SqlDialect } from '@rasm/database/sql-dialect';
import { Array, BigDecimal, Cause, DateTime, Deferred, Effect, Equal, Fiber, Number, Option, Order, Predicate, Queue, Record, Ref, Result, Schema, SchemaTransformation, Stream, Struct } from 'effect';
import { SqlClient, SqlResolver, Statement } from 'effect/sql';

// --- [VALUES] --------------------------------------------------------------------------

const rowCount = 501;
const rowsPerTenant = 2;
const int64 = { minimum: -(2n ** 63n), maximum: 2n ** 63n - 1n };
const ids = ['01900000-0000-7000-8000-000000000000', '01900000-0000-7000-8000-000000000001', '01900000-0000-7000-8000-000000000002', '01900000-0000-7000-8000-000000000003'] as const;
const marks = { open: '[', close: ']' };

// --- [TYPES] ---------------------------------------------------------------------------

const amounts = Table.make('amounts', { id: Schema.String, amount: Schema.BigDecimalFromString });
const Text = Schema.String.check(Schema.makeFilter((text) => text.isWellFormed() && !text.includes('\0'), { expected: 'well-formed text without U+0000' }));
const parents = Table.make('parents', { id: Schema.String, label: Schema.String });
const childReference = { references: [{ columns: ['parentId'], table: parents, onDelete: 'CASCADE' }] } as const;
const children = Table.make('children', { id: Schema.String, parentId: Schema.String, rank: Schema.Int }, childReference);
const annotated = Table.make('children', { ...children.schema.fields, note: Schema.NullOr(Schema.String) }, childReference);
const ranked = Table.make('children', { ...children.schema.fields, rank: Schema.Finite }, { ...childReference, retype: ['rank'] });
const annotatedParent = Table.make('parents', { ...parents.schema.fields, note: Schema.NullOr(Schema.String) });
const checkedParent = Table.make('parents', { ...parents.schema.fields, label: Schema.Literals(['Parent', 'Guardian']) }, { retype: ['label'] });
const authors = Table.make('authors', { id: Schema.String, favorite: Schema.NullOr(Schema.String) });
const books = Table.make('books', { id: Schema.String, authorId: Schema.String }, { references: [{ columns: ['authorId'], table: authors }] });
const readers = Table.make('authors', authors.schema.fields, { references: [{ columns: ['favorite'], table: books }] });
const values = Table.make('values', {
    id: Table.Uuid,
    count: Schema.BigIntFromString.check(Schema.isBetweenBigInt(int64)),
    amount: Schema.BigDecimalFromString,
    body: Schema.fromJsonString(Schema.Struct({ camelKey: Schema.Finite, label: Text })),
    bytes: Table.Bytes,
    at: Schema.DateFromString.check(Schema.isBetweenDate({ minimum: DateTime.toDateUtc(DateTime.makeUnsafe('0001-01-01T00:00:00.000Z')), maximum: DateTime.toDateUtc(DateTime.makeUnsafe('9999-12-31T23:59:59.999Z')) })),
    flag: Schema.BooleanFromBit,
    ratio: Schema.Finite,
    code: Text,
    note: Schema.OptionFromNullOr(Text),
});
const Generated = Schema.NonEmptyArray(Schema.Struct(Struct.omit(values.schema.fields, ['id']))).check(Schema.isMaxLength(ids.length));
const events = Table.make('events', { id: Schema.String, tenant: Schema.Int, at: Schema.DateTimeUtcFromString, kind: Schema.Literals(['view', 'buy']), note: Schema.NullOr(Schema.String) }, { indexes: [{ columns: ['tenant', 'at'] }] });
const pairs = Table.make('pairs', { parentId: Schema.String, childId: Schema.String, label: Schema.String }, { key: ['parentId', 'childId'] });
const preferences = Table.make('preferences', { scope: Schema.String, name: Schema.String, level: Schema.Int, note: Schema.NullOr(Schema.String) }, { key: ['scope', 'name'], defaults: { scope: 'shared', level: 3, note: null } });
const accounts = Table.make(
    'accounts',
    { id: Table.Uuid, email: Schema.String.check(Schema.isAscii()), deletedAt: Schema.NullOr(Schema.DateTimeUtcFromString), profile: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })), plan: Schema.String, active: Schema.BooleanFromBit },
    {
        generated: { plan: { from: 'profile', path: ['plan'] }, active: { where: { deletedAt: null } } },
        indexes: [
            { columns: [{ casefold: 'email' }], unique: true, where: { deletedAt: null } },
            { columns: ['plan'], include: ['email'] },
        ],
    },
);
const notes = Table.make('notes', { id: Schema.Int, title: Schema.String, body: Schema.String }, { fulltext: { columns: ['title', 'body'], tokenizer: Table.Tokenizer.Words({ configuration: 'simple', filters: ['unaccent'], tokenize: 'unicode61 remove_diacritics 2' }) } });
const fragments = Table.make('fragments', notes.schema.fields, { fulltext: { columns: ['title', 'body'], tokenizer: Table.Tokenizer.Trigram() } });

const Member = Schema.Struct({ id: Schema.Literals(['a', 'b', 'c', 'd', 'e', 'f']), team: Schema.NullOr(Schema.Literals(['x', 'y'])), level: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 2 })) });
const members = Table.make('members', Member.fields);
const Offered = Schema.NonEmptyArray(Member).check(Schema.isMaxLength(4));
const Where = Schema.Struct({
    team: Schema.optionalKey(Schema.Struct({ listed: Schema.NonEmptyArray(Member.fields.team).check(Schema.isMaxLength(2)), negated: Schema.Boolean })),
    level: Schema.optionalKey(Schema.Struct({ listed: Schema.NonEmptyArray(Member.fields.level).check(Schema.isMaxLength(2)), negated: Schema.Boolean, least: Member.fields.level })),
});
const Ordered = Schema.Array(Schema.Union([Schema.Literals(['id', 'level']), Schema.Struct({ descending: Schema.Literals(['id', 'level']) })])).check(Schema.isMaxLength(2));
const Position = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4 }));
const Step = Schema.TaggedUnion({
    Upsert: { offered: Offered, keep: Schema.Array(Schema.Literals(['team', 'level'])).check(Schema.isMaxLength(2)) },
    Ensure: { offered: Offered },
    Update: { where: Where, patch: Schema.Struct({ team: Schema.optionalKey(Member.fields.team), level: Member.fields.level }) },
    Delete: { where: Where },
    Select: { where: Where, order: Ordered, limit: Position, offset: Position, per: Schema.Boolean },
    Rest: { where: Where, order: Ordered, offset: Position },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const orders = { id: Order.mapInput(Order.String, ({ id }: typeof Member.Type) => id), level: Order.mapInput(Order.Number, ({ level }: typeof Member.Type) => level) };
const byId = Array.sort(orders.id);
const inOrder = (order: typeof Ordered.Type) => Array.sort(Order.combineAll([...order.map((entry) => (Predicate.isString(entry) ? orders[entry] : Order.flip(orders[entry.descending]))), orders.id]));
const selection = ({ team, level }: typeof Where.Type) => ({ ...(team && { team: team.negated ? { not: team.listed } : team.listed }), ...(level && { level: level.negated ? { not: level.listed, gte: level.least } : level.listed }) });
const matching =
    ({ team, level }: typeof Where.Type) =>
    (row: typeof Member.Type) =>
        (team === undefined || team.listed.includes(row.team) !== team.negated) && (level === undefined || (level.negated ? !level.listed.includes(row.level) && row.level >= level.least : level.listed.includes(row.level)));
const applyStep = (step: typeof Step.Type, contents: readonly (typeof Member.Type)[]) => {
    const stored = new Map(contents.map((row) => [row.id, row]));
    const settle = (rows: readonly (typeof Member.Type)[], answer: unknown) => ({ answer, contents: byId(new Map([...stored, ...rows.map((row) => [row.id, row] as const)]).values()) });
    return Step.match(step, {
        Upsert: ({ offered, keep }) => {
            const changed = offered.filter((row) => !Equal.equals(Struct.omit({ ...row, ...stored.get(row.id) }, keep), Struct.omit(row, keep)) || !stored.has(row.id));
            return settle(
                changed.map((row) => ({ ...row, ...Struct.pick({ ...row, ...stored.get(row.id) }, keep) })),
                byId(changed).map((row) => ({ row, inserted: !stored.has(row.id) })),
            );
        },
        Ensure: ({ offered }) =>
            settle(
                offered.filter(({ id }) => !stored.has(id)),
                byId(offered.map((row) => stored.get(row.id) ?? row)),
            ),
        Update: ({ where, patch }) => {
            const changed = contents.filter(matching(where)).map((row) => ({ ...row, ...patch }));
            return settle(changed, changed);
        },
        Delete: ({ where }) => ({ answer: contents.filter(matching(where)), contents: contents.filter((row) => !matching(where)(row)) }),
        Select: ({ where, order, limit, offset, per }) => {
            const ordered = inOrder(order)(contents.filter(matching(where)));
            const groups = per ? Record.values(Array.groupBy(ordered, ({ level }) => `${level}`)) : [ordered];
            return { answer: groups.flatMap((group) => group.slice(offset, offset + limit)), contents };
        },
        Rest: ({ where, order, offset }) => ({ answer: inOrder(order)(contents.filter(matching(where))).slice(offset), contents }),
    });
};
const run = Step.match({
    Upsert: ({ offered, keep }) => Effect.map(members.upsert(offered, { keep }), Array.sort(Order.mapInput(orders.id, ({ row }: { readonly row: typeof Member.Type }) => row))),
    Ensure: ({ offered }) => members.ensure(offered),
    Update: ({ where, patch }) => Effect.map(members.update(selection(where), patch), byId),
    Delete: ({ where }) => Effect.map(members.delete(selection(where)), byId),
    Select: ({ where, order, limit, offset, per }) => members.select(selection(where), per ? { order, limit, offset, per: 'level' } : { order, limit, offset }),
    Rest: ({ where, order, offset }) => Stream.runCollect(members.stream(selection(where), { order, offset })),
});

const selectIds = Effect.map((rows: readonly { readonly id: string }[]) => rows.map(Struct.get('id')));
const countStatements = Effect.fnUntraced(function* <A, E, R>(operation: Effect.Effect<A, E, R>) {
    const statementCount = yield* Ref.make(0);
    const rows = yield* Effect.provideService(operation, Statement.CurrentTransformer, (statement) => Effect.as(Ref.update(statementCount, Number.increment), statement));
    return { rows, statements: yield* Ref.get(statementCount) };
});
const pending = (database: Database) => Effect.map(database.plan(), Struct.pick(['statements', 'concurrent']));

// --- [FIXTURES] ------------------------------------------------------------------------

const everyFeature = Array.make(parents, children, accounts, events, notes, fragments, values);
const documents = Array.make({ id: 1, title: 'Concrete shell', body: 'Thin vaults' }, { id: 2, title: 'Timber frame', body: 'Glulam beams' }, { id: 3, title: 'Café crème', body: 'Voûte mince' });
const searches = [
    { table: notes, text: 'vaults', titles: ['Concrete shell'] },
    { table: notes, text: '"vaults', titles: ['Concrete shell'] },
    { table: notes, text: 'cafe CREME', titles: ['Café crème'] },
    { table: notes, text: 'shell thin', titles: ['Concrete shell'] },
    { table: notes, text: 'vault', titles: [] },
    { table: fragments, text: 'lulam', titles: ['Timber frame'] },
    { table: fragments, text: 'am', titles: ['Timber frame'] },
    { table: fragments, text: 'é', titles: ['Café crème'] },
    { table: fragments, text: 'shell Thin', titles: [] },
    { table: fragments, text: '%', titles: [] },
    { table: fragments, text: '_', titles: [] },
];
const epoch = DateTime.makeUnsafe('2026-01-01T00:00:00.000Z');
const event = (id: string, tenant: number, seconds: number) => events.schema.make({ id, tenant, at: DateTime.add(epoch, { seconds }), kind: 'view', note: null });
const account = (id: string, email: string, deletedAt: DateTime.Utc | null) => ({ id, email, deletedAt, profile: { plan: 'pro' } });

// --- [TESTS] ---------------------------------------------------------------------------

const relationalCases = {
    register(it: Vitest.MethodsNonLive<SqlDialect<'writes' | 'search'> | SqlClient.SqlClient>, dialect: { readonly fault: (error: unknown) => unknown; readonly unique: unknown; readonly reference: unknown; readonly isolated: number }) {
        it.effect(
            'writes, reads and deletes any number of rows in the statements one row takes',
            Effect.fnUntraced(function* () {
                const batch = Array.makeBy(rowCount, (index) => event(`e${index}`, index % 3, index));
                const cost = (rows: Array.NonEmptyReadonlyArray<typeof events.schema.Type>) => {
                    const id = Array.map(rows, Struct.get('id'));
                    return Effect.all({
                        inserted: countStatements(events.insert(rows)),
                        upserted: countStatements(events.upsert(rows)),
                        ensured: countStatements(events.ensure(rows)),
                        selected: countStatements(events.select({ id }, { order: ['at'] })),
                        found: countStatements(Effect.forEach(rows, (row) => events.get({ id: row.id }), { concurrency: 'unbounded' })),
                        deleted: countStatements(events.delete({ id })),
                    });
                };
                yield* Database.make({ tables: [events] }).reconcile();
                const one = yield* cost([batch[0]]);
                const { inserted, selected, ...rest } = yield* cost(batch);
                assert.deepStrictEqual(Record.map({ inserted, selected, ...rest }, Struct.get('statements')), { ...Record.map(one, Struct.get('statements')), inserted: 1, selected: 1, found: 1, deleted: 1 });
                assert.sameDeepMembers([...inserted.rows], batch);
                assert.deepStrictEqual(selected.rows, batch);
            }),
        );
        it.effect(
            'plans many tables in as many statements as one, and decodes each selected row once',
            Effect.fnUntraced(function* () {
                const decoded = yield* Ref.make(0);
                const counted = Schema.String.pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transformEffect({ decode: (text) => Effect.as(Ref.update(decoded, Number.increment), text), encode: Effect.succeed })));
                const countPlanStatements = (database: Database) => Effect.map(countStatements(database.plan()), Struct.get('statements'));
                const sheets = Array.makeBy(12, (index) => Table.make(`sheets_${index}`, { id: Schema.Int, code: counted }));
                yield* Database.make({ tables: sheets }).reconcile();
                assert.strictEqual(yield* countPlanStatements(Database.make({ tables: sheets })), yield* countPlanStatements(Database.make({ tables: [Array.headNonEmpty(sheets)] })));
                const rows = Array.makeBy(40, (id) => ({ id, code: `C-${id}` }));
                yield* Array.headNonEmpty(sheets).insert(rows);
                yield* Ref.set(decoded, 0);
                assert.lengthOf(yield* Array.headNonEmpty(sheets).select({}), rows.length);
                assert.strictEqual(yield* Ref.get(decoded), rows.length);
            }),
        );
        it.effect.each([
            { label: 'extend and retype a column to another storage type', extended: Array.make(parents, annotated), retyped: Array.make(parents, ranked), findings: [{ table: 'children', columns: ['rank'], option: 'retype' }], outcomes: [Array.make(parents, ranked)] },
            { label: 'extend and change only a column check', extended: Array.make(annotatedParent, children), retyped: Array.make(checkedParent, children), findings: [{ table: 'parents', columns: ['label'], option: 'retype' }], outcomes: [Array.make(annotatedParent, children), Array.make(checkedParent, children)] },
        ] as const)(
            'keeps rows and reaches a consistent schema when concurrent declarations $label',
            Effect.fnUntraced(function* ({ extended, retyped, findings, outcomes }) {
                yield* Database.make({ tables: [parents, children] }).reconcile();
                yield* parents.insert([{ id: 'p', label: 'Parent' }]);
                yield* children.insert([{ id: 'a', parentId: 'p', rank: 1 }]);
                const extend = Database.make({ tables: extended })
                    .reconcile()
                    .pipe(Effect.catchTag('DatabaseError', (error) => Effect.sync(() => assert.deepStrictEqual<unknown>(error.reason.findings.map(Struct.omit(['detail'])), findings))));
                yield* Effect.all([extend, Database.make({ tables: retyped }).reconcile()], { concurrency: 'unbounded' });
                const plans = yield* Effect.forEach(outcomes, (tables) => Database.make({ tables }).pipe(pending, Effect.result));
                assert.deepInclude(plans, Result.succeed({ statements: [], concurrent: [] }));
                assert.deepStrictEqual({ parents: yield* parents.select(), children: yield* children.select() }, { parents: [{ id: 'p', label: 'Parent' }], children: [{ id: 'a', parentId: 'p', rank: 1 }] });
            }),
        );
        it.effect(
            'maps camelCase fields to snake_case columns in every statement form',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [parents, children] }).reconcile();
                yield* Database.atomic([sql`INSERT INTO parents ${sql.insert({ id: 'p', label: 'Parent' })}`, sql`INSERT INTO children ${sql.insert({ id: 'a', parentId: 'p', rank: 1 })}`]);
                yield* sql`UPDATE children SET ${sql.update({ parentId: 'p', rank: 2 })} WHERE ${sql('parentId')} = ${'p'}`;
                assert.deepStrictEqual({ decoded: yield* children.select({ parentId: ['p'] }), raw: yield* sql.withoutTransforms()`SELECT parent_id FROM children` }, { decoded: [{ id: 'a', parentId: 'p', rank: 2 }], raw: [{ parent_id: 'p' }] });
            }),
        );
        it.effect(
            'refuses a row whose reference has no target and deletes rows with the target they cascade from',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [parents, children] }).reconcile();
                yield* parents.insert([{ id: 'p', label: 'Parent' }]);
                yield* children.insert([{ id: 'a', parentId: 'p', rank: 1 }]);
                const orphan = yield* Effect.flip(sql`INSERT INTO children ${sql.insert({ id: 'b', parentId: 'missing', rank: 2 })}`);
                yield* parents.delete({ id: ['p'] });
                assert.deepStrictEqual({ fault: dialect.fault(orphan), children: yield* children.select() }, { fault: dialect.reference, children: [] });
            }),
        );
        it.effect(
            'reconciles tables that reference each other and enforces both references',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const database = Database.make({ tables: [readers, books] });
                yield* database.reconcile();
                yield* readers.insert([{ id: 'a', favorite: null }]);
                yield* books.insert([{ id: 'b', authorId: 'a' }]);
                const faults = yield* Effect.forEach([sql`INSERT INTO books ${sql.insert({ id: 'c', authorId: 'missing' })}`, sql`UPDATE authors SET favorite = 'missing' WHERE id = 'a'`], (write) => write.pipe(Effect.flip, Effect.map(dialect.fault)));
                assert.deepStrictEqual({ faults, pending: yield* pending(database) }, { faults: [dialect.reference, dialect.reference], pending: { statements: [], concurrent: [] } });
            }),
        );
        it.effect(
            'plans nothing after reconciling references, partial, covering, and case-insensitive indexes, computed columns, and text search',
            Effect.fnUntraced(function* () {
                const database = Database.make({ tables: everyFeature });
                yield* database.reconcile();
                assert.deepStrictEqual({ pending: yield* pending(database), undeclared: yield* database.reconcile() }, { pending: { statements: [], concurrent: [] }, undeclared: { tables: [], columns: [], indexes: [], policies: [], references: [] } });
            }),
        );
        it.effect(
            'stores 64-bit integer limits, exact decimals, empty and full bytes, and astral code points',
            Effect.fnUntraced(function* () {
                const limits = Array.make(
                    {
                        id: ids[0],
                        count: int64.maximum,
                        amount: BigDecimal.fromStringUnsafe('12345678901234567890.123456789'),
                        body: { camelKey: Math.PI, label: '😀' },
                        bytes: Uint8Array.of(0, 0xff, 0),
                        at: DateTime.toDateUtc(DateTime.makeUnsafe('2026-10-17T12:00:00.123Z')),
                        flag: true,
                        ratio: -Number.Number.MAX_VALUE,
                        code: '😀😀',
                        note: Option.some('kept'),
                    },
                    {
                        id: ids[1],
                        count: int64.minimum,
                        amount: BigDecimal.fromStringUnsafe('-0.000000000000000001'),
                        body: { camelKey: -Number.Number.MIN_VALUE, label: '' },
                        bytes: new Uint8Array(),
                        at: DateTime.toDateUtc(DateTime.makeUnsafe('1969-07-20T20:17:40.500Z')),
                        flag: false,
                        ratio: Number.Number.MIN_VALUE,
                        code: '',
                        note: Option.none(),
                    },
                );
                yield* Database.make({ tables: [values] }).reconcile();
                yield* values.insert(limits);
                assertEquals(yield* values.select({ count: [int64.minimum, int64.maximum] }, { order: ['id'] }), limits);
            }),
        );
        it.effect.prop(
            'answers and stores what a plain list does, after any writes and reads',
            { start: Schema.Record(Member.fields.id, Member.mapFields(Struct.omit(['id']))), steps: Schema.Array(Step).check(Schema.isMaxLength(6)) },
            Effect.fnUntraced(function* ({ start, steps }) {
                const seeded = Record.collect(start, (id, row) => ({ ...row, id }));
                yield* Database.make({ tables: [members] }).reconcile();
                yield* members.delete({});
                yield* Effect.forEach(Array.chunksOf(seeded, seeded.length), (rows) => members.insert(rows), { discard: true });
                yield* Effect.reduce(
                    steps.map((step) => ('offered' in step ? { ...step, offered: Array.dedupeWith(step.offered, (left, right) => left.id === right.id) } : step)),
                    (): readonly (typeof Member.Type)[] => byId(seeded),
                    Effect.fnUntraced(function* (before, step) {
                        const { answer, contents } = applyStep(step, before);
                        assert.deepStrictEqual<unknown>({ answer: yield* run(step), contents: yield* members.select({}, { order: ['id'] }), total: yield* members.count() }, { answer, contents, total: contents.length });
                        return contents;
                    }),
                );
            }),
            { arbitrary: { runs: 40 } },
        );
        it.effect.prop(
            'returns every generated row unchanged after insert',
            { generated: Generated },
            Effect.fnUntraced(function* ({ generated }) {
                const batch = Array.zipWith(generated, ids, (row, id) => ({ ...row, id }));
                yield* Database.make({ tables: [values] }).reconcile();
                const inserted = yield* values.insert(batch);
                const selected = yield* values.select({ id: Array.map(batch, Struct.get('id')) });
                assertEquals({ inserted, selected }, { inserted: batch, selected: batch });
            }),
            { arbitrary: { runs: 12, concurrency: dialect.isolated } },
        );
        it.effect(
            'returns each offered row it inserted or changed with whether it was inserted, keeps selectIds fields on update, and leaves equal rows unreturned',
            Effect.fnUntraced(function* () {
                const stays = event('a', 0, 1);
                const changes = event('b', 0, 2);
                const arrives = event('c', 1, 3);
                const changed = { ...changes, kind: 'buy' as const, at: DateTime.add(epoch, { days: 1 }) };
                yield* Database.make({ tables: [events] }).reconcile();
                const first = yield* events.upsert([stays, changes]);
                const second = yield* events.upsert([stays, changed, arrives], { keep: ['at'] });
                const repeated = yield* Effect.flip(events.upsert([stays, stays]));
                assert.deepStrictEqual(
                    { first, second: Array.sortWith(second, ({ row }) => row.id, Order.String), repeated: repeated._tag, stored: yield* events.select({ tenant: [0, 1] }, { order: ['id'] }) },
                    {
                        first: [
                            { row: stays, inserted: true },
                            { row: changes, inserted: true },
                        ],
                        second: [
                            { row: changed, inserted: false },
                            { row: arrives, inserted: true },
                        ],
                        repeated: 'SchemaError',
                        stored: [stays, { ...changes, kind: 'buy' }, arrives],
                    },
                );
            }),
        );
        it.effect(
            'ensures a missing row by inserting it and a stored row by returning it unchanged, once for a repeated key',
            Effect.fnUntraced(function* () {
                const existing = event('a', 0, 1);
                const added = event('b', 0, 2);
                const repeated = event('c', 1, 3);
                yield* Database.make({ tables: [events] }).reconcile();
                yield* events.insert([existing]);
                assert.deepStrictEqual(yield* events.ensure([{ ...existing, kind: 'buy' }, added, repeated, repeated]), [existing, added, repeated]);
                assert.deepStrictEqual(yield* events.select(), [existing, added, repeated]);
            }),
        );
        it.effect(
            'writes the declared default of each field a row leaves out, one of its key included',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [preferences] }).reconcile();
                const zoom = { scope: 'shared', name: 'zoom', level: 3, note: null };
                const grid = { scope: 'shared', name: 'grid', level: 3, note: null };
                const snap = { scope: 'own', name: 'snap', level: 7, note: 'kept' };
                assert.deepStrictEqual<unknown>(
                    { inserted: yield* preferences.insert([{ name: 'zoom' }]), ensured: yield* preferences.ensure([{ name: 'grid' }]), upserted: yield* preferences.upsert([{ name: 'zoom', level: 5 }, snap]), stored: yield* preferences.select({}, { order: ['name'] }) },
                    {
                        inserted: [zoom],
                        ensured: [grid],
                        upserted: [
                            { row: snap, inserted: true },
                            { row: { ...zoom, level: 5 }, inserted: false },
                        ],
                        stored: [grid, snap, { ...zoom, level: 5 }],
                    },
                );
            }),
        );
        it.effect(
            'selects by one, listed, excluded, and null values, ordered, limited, and rowsPerTenant per group',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [events] }).reconcile();
                yield* events.insert([event('a', 0, 1), event('b', 0, 2), event('c', 0, 3), event('d', 1, 4), { ...event('e', 1, 5), kind: 'buy', note: 'kept' }, event('f', 2, 6), { ...event('g', 2, 7), kind: 'buy', note: 'other' }]);
                assert.deepStrictEqual(
                    yield* Effect.all({
                        one: selectIds(events.select({ tenant: 2, at: DateTime.add(epoch, { seconds: 6 }) })),
                        listed: selectIds(events.select({ tenant: [0, 2], kind: 'view' })),
                        excluded: selectIds(events.select({ tenant: { not: 0 } })),
                        excludedList: selectIds(events.select({ tenant: { not: [0, 1] } })),
                        absent: selectIds(events.select({ note: null }, { limit: rowsPerTenant })),
                        present: selectIds(events.select({ note: { not: null } })),
                        either: selectIds(events.select({ note: [null, 'kept'], tenant: [1] })),
                        neither: selectIds(events.select({ note: { not: [null, 'kept'] } })),
                        descending: selectIds(events.select({ tenant: [0] }, { order: [{ descending: 'at' }] })),
                        absentLast: selectIds(events.select({}, { order: ['note'] })),
                        absentLastDescending: selectIds(events.select({}, { order: [{ descending: 'note' }], limit: 3 })),
                        newest: selectIds(events.select({ tenant: [0, 1, 2] }, { order: [{ descending: 'at' }], limit: rowsPerTenant, per: 'tenant' })),
                    }),
                    {
                        one: ['f'],
                        listed: ['a', 'b', 'c', 'f'],
                        excluded: ['d', 'e', 'f', 'g'],
                        excludedList: ['f', 'g'],
                        absent: ['a', 'b'],
                        present: ['e', 'g'],
                        either: ['d', 'e'],
                        neither: ['g'],
                        descending: ['c', 'b', 'a'],
                        absentLast: ['e', 'g', 'a', 'b', 'c', 'd', 'f'],
                        absentLastDescending: ['g', 'e', 'a'],
                        newest: ['c', 'b', 'e', 'd', 'g', 'f'],
                    },
                );
            }),
        );
        it.effect(
            'gets, updates, counts, checks existence, and refuses an empty update patch',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 0, 2), event('c', 1, 3), event('d', 1, 4), event('e', 2, 5));
                yield* Database.make({ tables: [events] }).reconcile();
                yield* events.insert(batch);
                const updated = yield* events.update({ tenant: [1] }, { kind: 'buy', note: 'promoted' });
                const emptyPatch = yield* Effect.flip(events.update({ id: ['a'] }, {}));
                assert.deepStrictEqual(
                    {
                        found: yield* events.get({ id: 'c' }),
                        missing: yield* events.get({ id: 'missing' }),
                        updated: Array.sortWith(updated, Struct.get('id'), Order.String).map(Struct.pick(['id', 'kind', 'note'])),
                        emptyPatch: emptyPatch._tag,
                        total: yield* events.count(),
                        bought: yield* events.count({ kind: ['buy'] }),
                        exists: yield* events.exists({ note: ['promoted'] }),
                        absent: yield* events.exists({ id: ['missing'] }),
                    },
                    {
                        found: Option.some({ ...batch[2], kind: 'buy', note: 'promoted' }),
                        missing: Option.none(),
                        updated: [
                            { id: 'c', kind: 'buy', note: 'promoted' },
                            { id: 'd', kind: 'buy', note: 'promoted' },
                        ],
                        emptyPatch: 'SchemaError',
                        total: 5,
                        bought: 2,
                        exists: true,
                        absent: false,
                    },
                );
            }),
        );
        it.effect(
            'filters ranges, refuses an empty range, paginates with offset, and streams rows',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 0, 2), event('c', 1, 3), event('d', 1, 4), event('e', 2, 5));
                yield* Database.make({ tables: [events] }).reconcile();
                yield* events.insert(batch);
                const emptyRange = yield* Effect.flip(events.select({ at: {} }));
                assert.deepStrictEqual(
                    {
                        emptyRange: emptyRange._tag,
                        gt: yield* selectIds(events.select({ at: { gt: DateTime.add(epoch, { seconds: 3 }) } }, { order: ['id'] })),
                        between: yield* selectIds(events.select({ at: { between: [DateTime.add(epoch, { seconds: 2 }), DateTime.add(epoch, { seconds: 4 })] } }, { order: ['id'] })),
                        bounded: yield* selectIds(events.select({ tenant: { gte: 1, lt: 2 } }, { order: ['id'] })),
                        paged: yield* selectIds(events.select({}, { order: ['id'], limit: 2, offset: 1 })),
                        skipped: yield* selectIds(events.select({}, { order: ['id'], offset: 3 })),
                        streamed: (yield* Stream.runCollect(events.stream({}, { order: ['id'], limit: 3 }))).map(Struct.get('id')),
                    },
                    { emptyRange: 'SchemaError', gt: ['d', 'e'], between: ['b', 'c', 'd'], bounded: ['c', 'd'], paged: ['b', 'c'], skipped: ['d', 'e'], streamed: ['a', 'b', 'c'] },
                );
            }),
        );
        it.effect.prop(
            'compares and orders decimals by their value',
            { units: Schema.NonEmptyArray(Schema.Int.check(Schema.isBetween({ minimum: -2000, maximum: 2000 }))).check(Schema.isMaxLength(6)), limit: Schema.Int.check(Schema.isBetween({ minimum: -200, maximum: 200 })) },
            Effect.fnUntraced(function* ({ units, limit }) {
                yield* Database.make({ tables: [amounts] }).reconcile();
                yield* amounts.delete({});
                const items = Array.map(Array.dedupe(units), (unit) => ({ id: `${unit}`, amount: BigDecimal.make(BigInt(unit), 2) }));
                yield* amounts.insert(items);
                const least = BigDecimal.make(BigInt(limit), 1);
                const byAmount = Array.sort(Order.mapInput(BigDecimal.Order, ({ amount }: (typeof items)[number]) => amount));
                const { above, ordered } = yield* Effect.all({ above: amounts.select({ amount: { gte: least } }, { order: ['amount'] }), ordered: amounts.select({}, { order: [{ descending: 'amount' }] }) });
                assert.deepStrictEqual({ above: above.map(Struct.get('id')), ordered: ordered.map(Struct.get('id')) }, { above: byAmount(items.filter(({ amount }) => BigDecimal.isGreaterThanOrEqualTo(amount, least))).map(Struct.get('id')), ordered: byAmount(items).toReversed().map(Struct.get('id')) });
            }),
            { arbitrary: { runs: 20 } },
        );
        it.effect(
            'states what an operation runs, and writes two tables as one or not at all',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [parents, children] }).reconcile();
                yield* parents.insert([{ id: 'p', label: 'Parent' }]);
                const child = { id: 'a', parentId: 'p', rank: 1 };
                const updates = yield* Queue.unbounded<readonly (typeof child)[]>();
                yield* children.watch().pipe(
                    Stream.runForEach((rows) => Queue.offer(updates, rows)),
                    Effect.forkScoped,
                );
                const before = yield* Queue.take(updates);
                const returned = yield* Database.atomic([yield* children.statement.insert([child]), yield* parents.statement.update({ id: 'p' }, { label: 'Renamed' })], { tables: [children, parents] });
                const refused = yield* Database.atomic([yield* parents.statement.update({ id: 'p' }, { label: 'Lost' }), yield* children.statement.insert([{ id: 'b', parentId: 'missing', rank: 2 }])]).pipe(Effect.flip, Effect.map(dialect.fault));
                const counted = yield* Effect.flatten(children.statement.count({ rank: 1 }));
                assert.deepStrictEqual<unknown>(
                    { before, returned, after: yield* Queue.take(updates), refused, stored: yield* parents.select(), counted: counted.map(({ count }) => Number.Number(count)) },
                    { before: [], returned: [[child], [{ id: 'p', label: 'Renamed' }]], after: [child], refused: dialect.reference, stored: [{ id: 'p', label: 'Renamed' }], counted: [1] },
                );
            }),
        );
        it.effect(
            'retypes a key with the column that references it, and keeps the reference',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const owners = (key: typeof Schema.Int | typeof Schema.String) => Table.make('owners', { id: key }, { retype: ['id'] });
                const owned = (key: typeof Schema.Int | typeof Schema.String) => Table.make('owned', { id: Schema.Int, ownerId: key }, { retype: ['ownerId'], references: [{ columns: ['ownerId'], table: owners(key) }] });
                yield* Database.make({ tables: [owned(Schema.Int), owners(Schema.Int)] }).reconcile();
                yield* sql`INSERT INTO owners (id) VALUES (7)`;
                yield* sql`INSERT INTO owned (id, owner_id) VALUES (1, 7)`;
                const retyped = Database.make({ tables: [owned(Schema.String), owners(Schema.String)] });
                yield* retyped.reconcile();
                const orphan = yield* Effect.flip(sql`INSERT INTO owned (id, owner_id) VALUES (2, 'none')`);
                assert.deepStrictEqual({ fault: dialect.fault(orphan), stored: yield* owned(Schema.String).select(), pending: yield* pending(retyped) }, { fault: dialect.reference, stored: [{ id: 1, ownerId: '7' }], pending: { statements: [], concurrent: [] } });
            }),
        );
        it.effect(
            'refuses retiring a table an undeclared table still references',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [parents, children] }).reconcile();
                const refused = yield* Effect.flip(Database.make({ tables: [events], retired: ['parents'] }).reconcile());
                assertInstanceOf(refused, DatabaseError);
                assert.deepStrictEqual(refused.reason.findings.map(Struct.omit(['detail'])), [{ table: 'children', columns: ['parent_id'], option: 'references', target: 'parents' }]);
            }),
        );
        it.effect(
            'batches concurrent single and composite camelCase key lookups through one resolver and fails missing keys with NoSuchElementError',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 1, 2));
                const composite = Array.make({ parentId: 'p1', childId: 'c1', label: 'one' }, { parentId: 'p1', childId: 'c2', label: 'distractor' }, { parentId: 'p2', childId: 'c2', label: 'two' });
                yield* Database.make({ tables: [events, pairs] }).reconcile();
                yield* events.insert(batch);
                yield* pairs.insert(composite);
                const resolver = events.resolver();
                const pairResolver = pairs.resolver();
                assert.deepStrictEqual(
                    yield* Effect.all(
                        {
                            first: SqlResolver.request({ id: 'a' }, resolver),
                            second: SqlResolver.request({ id: 'b' }, resolver),
                            missing: Effect.flip(SqlResolver.request({ id: 'missing' }, resolver)).pipe(Effect.map(Struct.get('_tag'))),
                            pairDirect: pairs.get({ parentId: 'p1', childId: 'c1' }),
                            pairOne: SqlResolver.request({ parentId: 'p1', childId: 'c1' }, pairResolver),
                            pairTwo: SqlResolver.request({ parentId: 'p2', childId: 'c2' }, pairResolver),
                            pairMissing: Effect.flip(SqlResolver.request({ parentId: 'p2', childId: 'c1' }, pairResolver)).pipe(Effect.map(Struct.get('_tag'))),
                        },
                        { concurrency: 'unbounded' },
                    ),
                    { first: batch[0], second: batch[1], missing: 'NoSuchElementError', pairDirect: Option.some(composite[0]), pairOne: composite[0], pairTwo: composite[2], pairMissing: 'NoSuchElementError' },
                );
            }),
        );
        it.effect(
            'removes matching rows and returns them',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 1, 2), event('c', 0, 3));
                yield* Database.make({ tables: [events] }).reconcile();
                yield* events.insert(batch);
                const removed = yield* events.delete({ tenant: [0] });
                assert.deepStrictEqual({ removed: Array.sortWith(removed, Struct.get('id'), Order.String), stored: yield* events.select({ tenant: [0, 1] }) }, { removed: [batch[0], batch[2]], stored: [batch[1]] });
            }),
        );
        it.effect(
            'keeps one live account per email ignoring ASCII case and computes columns from JSON and predicates',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [accounts] }).reconcile();
                yield* accounts.insert([account(ids[0], 'A@example.com', epoch), account(ids[1], 'a@example.com', null)]);
                const duplicate = yield* Effect.flip(accounts.insert([account(ids[2], 'A@EXAMPLE.COM', null)]));
                assert.deepStrictEqual(
                    { fault: dialect.fault(duplicate), stored: (yield* accounts.select({ plan: ['pro'] }, { order: ['id'] })).map(Struct.pick(['email', 'plan', 'active'])) },
                    {
                        fault: dialect.unique,
                        stored: [
                            { email: 'A@example.com', plan: 'pro', active: false },
                            { email: 'a@example.com', plan: 'pro', active: true },
                        ],
                    },
                );
            }),
        );
        it.effect.each(searches)(
            'finds $titles for $text',
            Effect.fnUntraced(function* ({ table, text, titles }) {
                yield* Database.make({ tables: [notes, fragments] }).reconcile();
                yield* table.insert(documents);
                assert.deepStrictEqual(yield* table.search({ text, limit: documents.length }).pipe(Effect.map(Array.map(({ row }) => row.title))), titles);
            }),
        );
        it.effect(
            'searches among the rows a condition leaves',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [notes, fragments] }).reconcile();
                yield* notes.insert(documents);
                yield* fragments.insert(documents);
                const mapIds = Effect.map(Array.map(({ row }: { readonly row: { readonly id: number } }) => row.id));
                assert.deepStrictEqual(
                    yield* Effect.all({
                        fragments: Effect.map(fragments.search({ text: 'a', limit: documents.length, where: { id: { gt: 1 } } }).pipe(mapIds), Array.sort(Order.Number)),
                        longer: fragments.search({ text: 'fra', limit: documents.length, where: { title: { not: 'Timber frame' } } }).pipe(mapIds),
                        words: notes.search({ text: 'vaults', limit: documents.length, where: { id: [1, 2] } }).pipe(mapIds),
                        elsewhere: notes.search({ text: 'vaults', limit: documents.length, where: { id: { not: 1 } } }).pipe(mapIds),
                    }),
                    { fragments: [2, 3], longer: [], words: [1], elsewhere: [] },
                );
            }),
        );
        it.effect(
            'marks each matched word and fragment in its own column and follows updates',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [notes, fragments] }).reconcile();
                yield* notes.insert(documents);
                yield* fragments.insert(documents);
                const highlights = yield* Effect.all({ words: Effect.map(notes.search({ text: 'cafe CREME', limit: documents.length, marks }), Array.map(Struct.get('highlight'))), fragments: Effect.map(fragments.search({ text: 'lulam', limit: documents.length, marks }), Array.map(Struct.get('highlight'))) });
                yield* sql`UPDATE notes SET body = 'Steel cables' WHERE id = 1`;
                const followed = yield* Effect.forEach(['vaults', 'steel'], (text) => notes.search({ text, limit: documents.length }).pipe(Effect.map(Array.map(({ row }) => row.title))));
                assert.deepStrictEqual({ highlights, followed }, { highlights: { words: [Option.some({ title: '[Café] [crème]', body: 'Voûte mince' })], fragments: [Option.some({ title: 'Timber frame', body: 'G[lulam] beams' })] }, followed: [[], ['Concrete shell']] });
            }),
        );
        it.effect(
            'highlights short trigram queries and returns no matches for empty or whitespace queries',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [notes, fragments] }).reconcile();
                yield* notes.insert(documents);
                yield* fragments.insert(documents);
                const results = yield* Effect.all({
                    shortMarked: Effect.map(fragments.search({ text: 'am', limit: documents.length, marks }), Array.map(Struct.get('highlight'))),
                    emptyWords: notes.search({ text: '', limit: documents.length, marks }),
                    blankWords: notes.search({ text: '   ', limit: documents.length, marks }),
                    emptyTrigram: fragments.search({ text: '', limit: documents.length, marks }),
                    blankTrigram: fragments.search({ text: '   ', limit: documents.length, marks }),
                });
                assert.deepStrictEqual(results, { shortMarked: [Option.some({ title: 'Timber fr[am]e', body: 'Glul[am] be[am]s' })], emptyWords: [], blankWords: [], emptyTrigram: [], blankTrigram: [] });
            }),
        );
    },

    watchCommit: Effect.gen(function* () {
        const watched = Table.make('watched', { id: Schema.String, title: Schema.String });
        const sql = yield* SqlClient.SqlClient;
        yield* Database.make({ tables: [watched] }).reconcile();
        const firstRead = yield* Deferred.make<void>();
        const watcher = yield* watched.watch({}, { order: ['id'] }).pipe(
            Stream.tap(() => Deferred.succeed(firstRead, undefined)),
            Stream.take(2),
            Stream.runCollect,
            Effect.forkChild,
        );
        yield* Deferred.await(firstRead);
        const rolled = { id: 'rolled', title: 'Aborted' };
        const aborted = yield* sql
            .withTransaction(
                watched.insert([rolled]).pipe(
                    Effect.andThen(watched.select()),
                    Effect.tap((rows) => Effect.sync(() => assert.deepStrictEqual(rows, [rolled]))),
                    Effect.andThen(Effect.fail(new Cause.IllegalArgumentError('abort'))),
                ),
            )
            .pipe(Effect.flip);
        const committed = { id: 'kept', title: 'Committed' };
        yield* sql.withTransaction(watched.insert([committed]));
        assert.deepStrictEqual({ aborted: aborted._tag, snapshots: yield* Fiber.join(watcher) }, { aborted: 'IllegalArgumentError', snapshots: [[], [committed]] });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { relationalCases };
