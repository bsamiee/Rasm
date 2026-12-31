import { assert, type Vitest } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Database } from '@rasm/database/database';
import { DatabaseError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import { SqlDialect } from '@rasm/database/sql-dialect';
import { Array, DateTime, Effect, Equal, Function, Order, Record, Schema, Struct } from 'effect';
import { SqlClient, type SqlError } from 'effect/sql';

// --- [VALUES] --------------------------------------------------------------------------

const left = 'leftxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx';
const retiredName = 'spentxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx';
const right = 'rightxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx';
const spare = 'sparexxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx';

const names = ['one', 'two', 'three', 'four'];
const rotation = { previousNames: { two: 'one', three: 'two', one: 'three' }, retype: ['one', 'two', 'three'] } as const;
const widened: Partial<Record.ReadonlyRecord<keyof typeof released, keyof typeof released>> = { whole: 'real', state: 'text' };

// --- [TYPES] ---------------------------------------------------------------------------

type Command = <A, E, R>(statement: Effect.Effect<A, E, R>) => Effect.Effect<A, E, R>;

interface Released {
    readonly table: string;
    readonly columns: readonly (Omit<(typeof Release.Type)['columns'][number], 'name' | 'fate'> & { readonly key: number; readonly name: string })[];
    readonly extras: readonly ('computed' | 'owner')[];
    readonly handmade: readonly { readonly name: string; readonly key: number }[];
    readonly retired: readonly string[];
    readonly renames: readonly Record.ReadonlyRecord<string, string>[];
    readonly rows: readonly ReadonlyMap<number, string | number>[];
}

// --- [SCHEMAS]

const kinds = {
    text: Schema.String,
    count: Schema.Int,
    ratio: Schema.Finite,
    flag: Schema.BooleanFromBit,
    at: Schema.DateTimeUtcFromString,
    uuid: Table.Uuid,
    body: Schema.fromJsonString(Schema.Struct({ camelKey: Schema.Finite })),
    amount: Schema.BigDecimalFromString,
    wide: Schema.BigIntFromString,
    bytes: Table.Bytes,
    state: Schema.Literals(['open', 'closed']),
    code: Schema.String.check(Schema.isBetweenCodePoints(1, 2)),
} as const;

const TableShapes = Schema.NonEmptyArray(Schema.Struct({ columns: Schema.Array(Schema.Struct({ kind: Schema.Literals(Record.keys(kinds)), nullable: Schema.Boolean, indexed: Schema.Boolean })).check(Schema.isMaxLength(5)) })).check(Schema.isMaxLength(3));

const released = { text: Schema.String, state: Schema.Literals(['odd', 'even']), whole: Schema.Int, real: Schema.Finite, link: Schema.Int } as const;

const Release = Schema.Struct({
    table: Schema.Literals(['first', 'second']),
    columns: Schema.Array(Schema.Struct({ kind: Schema.Literals(Struct.keys(released)), fate: Schema.Literals(['keep', 'rename', 'widen', 'retire']), name: Schema.Natural, index: Schema.Literals(['none', 'plain', 'partial']), required: Schema.Boolean })).check(Schema.isMinLength(2), Schema.isMaxLength(3)),
    computed: Schema.Boolean,
    owner: Schema.Boolean,
    searched: Schema.Boolean,
    handmade: Schema.Boolean,
});

// --- [TABLES]

const person = { id: Schema.String, label: Schema.String, rank: Schema.Int };
const people = Table.make('people', person);
const peopleLabelRetyped = Table.make('people', { ...person, label: Schema.Int });
const peopleNoteReplaced = Table.make('people', { ...person, note: Schema.NullOr(Schema.Int) }, { retired: ['note'] });
const peopleNoteRetired = Table.make('people', person, { retired: ['note'] });
const peopleRankRetyped = Table.make('people', { ...person, rank: Schema.Finite }, { retype: ['rank'] });
const peopleWithNote = Table.make('people', { ...person, note: Schema.NullOr(Schema.String) });
const peopleWithOwner = Table.make('people', { ...person, owner: Schema.String });
const peopleWithState = Table.make('people', { ...person, note: Schema.NullOr(Schema.String), state: Schema.String }, { defaults: { state: 'open' } });
const peopleWithoutRank = Table.make('people', Struct.omit(person, ['rank']));
const peopleRankRetired = Table.make('people', peopleWithoutRank.schema.fields, { retired: ['rank'] });
const persons = Table.make('persons', { id: Schema.String, title: Schema.String, rank: Schema.Int }, { renamedFrom: 'people', previousNames: { title: 'label' } });
const pets = Table.make('pets', { id: Schema.String, ownerId: Schema.String });

const sides = Schema.Literals(['left', 'middle', 'right']);
const ringed = Table.make('rings', { id: Schema.String, one: Schema.String, two: sides, three: sides });
const rotatedRings = Table.make('rings', { ...ringed.schema.fields, one: sides, two: Schema.String }, rotation);
const uniform = Table.make('rings', { ...rotatedRings.schema.fields, two: sides }, rotation);

const longNamed = Table.make('lengths', { id: Schema.String, [left]: Schema.String, [right]: Schema.String, [retiredName]: Schema.String, [spare]: Schema.String }, { indexes: [{ columns: [left] }, { columns: [right] }] });
const longTraded = Table.make('lengths', { id: Schema.String, [left]: Schema.String, [right]: Schema.String, [retiredName]: Schema.String }, { previousNames: { [left]: right, [right]: left, [retiredName]: spare }, retired: [retiredName], indexes: [{ columns: [left] }, { columns: [right] }] });

const unions = Table.make('unions', { id: Schema.String, real: Schema.Union([Schema.Literal(1), Schema.Finite]), whole: Schema.Union([Schema.Literal(1), Schema.Int]), text: Schema.Union([Schema.FiniteFromString, Schema.String]) });

const bounded = Table.make('bounded', {
    id: Schema.String,
    ratio: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    positive: Schema.Finite.check(Schema.isGreaterThan(0)),
    code: Schema.String.check(Schema.isBetweenCodePoints(1, 2)),
    nonEmpty: Schema.NonEmptyString,
    asciiTag: Schema.String.check(Schema.isAscii(), Schema.isMaxLength(3)),
    state: Schema.Literals(['open', 'closed']),
    level: Schema.Literals([1, 2]),
    step: Schema.Int.check(Schema.isMultipleOf(5)),
    slug: Schema.String.check(Schema.isLowercased()),
    shout: Schema.String.check(Schema.isUppercased()),
    count: Schema.Int,
    since: Schema.DateFromString.check(DateTime.makeUnsafe('2026-01-01T00:00:00.000Z').pipe(DateTime.toDateUtc, Schema.isGreaterThanOrEqualToDate)),
    wide: Schema.BigIntFromString.check(Schema.isBetweenBigInt({ minimum: -7n, maximum: 7n })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const planOf = (database: Database) => Effect.map(database.plan(), Struct.pick(['statements', 'concurrent']));
const selectAll = (table: string) => SqlClient.SqlClient.use((sql) => sql`SELECT * FROM ${sql(table)} ORDER BY 1`);

const release = (previous: Released, { table, columns, ...flags }: typeof Release.Type): Released & { readonly renamed: Record.ReadonlyRecord<string, string> } => {
    const survivors = previous.columns.flatMap((column, position) => {
        const { fate, name, kind, index, required } = columns[position] ?? { ...column, fate: 'keep' as const, name: 0 };
        return fate === 'retire' ? [] : [{ key: column.key, from: column.name, to: fate === 'rename' ? name : undefined, index, required: required && previous.rows.every((row) => row.has(column.key)), kind: fate === 'widen' || kind === 'real' ? (widened[column.kind] ?? column.kind) : column.kind }];
    });
    const added = columns.slice(previous.columns.length).map(({ name, kind, index, required }, position) => ({ kind, index, required: required && Array.isReadonlyArrayEmpty(previous.rows), key: previous.rows.length * names.length + position, from: undefined, to: name }));
    const fixedNames = new Set(survivors.filter(({ to }) => to === undefined).map(Struct.get('from')));
    const [, assignments] = Array.mapAccum(
        [...survivors, ...added],
        names.filter((name) => !fixedNames.has(name)),
        (free, { from, to, ...column }) => {
            const position = to === undefined ? free.length : to % free.length;
            return [free.toSpliced(position, 1), { from, column: { ...column, name: free[position] ?? from ?? '' } }];
        },
    );
    const renamed = Record.fromEntries(assignments.flatMap(({ from, column: { name } }) => (from === undefined || from === name ? [] : [[name, from]])));
    const next = assignments.map(Struct.get('column'));
    const extras = (['computed', 'owner'] as const).filter((extra) => flags[extra] && Array.isReadonlyArrayNonEmpty(next));
    const survivorKeys = new Set(survivors.map(Struct.get('key')));
    return previous.renames.some(Equal.equals(renamed)) && Record.size(renamed) > 1
        ? release(previous, { ...flags, table, columns: columns.map((column, position) => ({ ...column, fate: position < previous.columns.length && column.fate === 'rename' ? 'keep' : column.fate })) })
        : {
              table,
              renamed,
              extras,
              columns: next,
              handmade: previous.handmade.filter(({ key }) => survivorKeys.has(key)),
              retired: [...previous.retired, ...previous.columns.filter(({ key }) => !survivorKeys.has(key)).map(Struct.get('name')), ...Array.difference(previous.extras, extras)],
              renames: [...previous.renames, renamed],
              rows: previous.rows,
          };
};

// --- [FIXTURES] ------------------------------------------------------------------------

const firstDeclaration = {
    declared: [people, pets],
    rows: {
        people: [
            { id: 'p', label: 'Parent', rank: 1 },
            { id: 'q', label: 'Second', rank: 2 },
        ],
        pets: [{ id: 'a', ownerId: 'p' }],
    },
} as const;

const nothingUndeclared = { tables: [], columns: [], indexes: [], policies: [], references: [] };

const transitions = [
    { label: 'creates each declared table', steps: [firstDeclaration], stored: firstDeclaration.rows },
    { label: 'renames a table and a column keeping rows', steps: [firstDeclaration, { declared: [persons, pets] }], stored: { pets: firstDeclaration.rows.pets, persons: firstDeclaration.rows.people.map(({ label, ...row }) => ({ ...row, title: label })) } },
    {
        label: 'renames back keeping rows when the older declaration runs after the rename',
        steps: [firstDeclaration, { declared: [persons, pets], rows: { persons: [{ id: 'r', title: 'Third', rank: 3 }] } }, { declared: [people, pets] }],
        stored: { ...firstDeclaration.rows, people: [...firstDeclaration.rows.people, { id: 'r', label: 'Third', rank: 3 }] },
    },
    {
        label: 'turns three columns under the names of one another once, each check with its column',
        steps: [{ declared: [ringed], rows: { rings: [{ id: 'r', one: 'middle', two: 'left', three: 'right' }] } }, { declared: [rotatedRings] }, { declared: [rotatedRings] }, { declared: [uniform] }],
        stored: { rings: [{ id: 'r', one: 'right', two: 'middle', three: 'left' }] },
    },
    {
        label: 'trades two names of 63 bytes and gives a third to another column in one release',
        steps: [{ declared: [longNamed], rows: { lengths: [{ id: 'r', [left]: 'a', [right]: 'b', [retiredName]: 'c', [spare]: 'd' }] } }, { declared: [longTraded] }],
        stored: { lengths: [{ id: 'r', [left]: 'b', [right]: 'a', [retiredName]: 'd' }] },
    },
    { label: 'drops a retired column and a retired table', steps: [firstDeclaration, { declared: [peopleRankRetired], retired: ['pets'] }], stored: { people: firstDeclaration.rows.people.map(Struct.omit(['rank'])) } },
    { label: 'keeps and reports a column and a table its declaration leaves out', steps: [firstDeclaration, { declared: [peopleWithoutRank] }], stored: firstDeclaration.rows, undeclared: { ...nothingUndeclared, tables: ['pets'], columns: [{ table: 'people', column: 'rank' }] } },
    { label: 'adds a nullable column as null and a required column as its declared default', steps: [firstDeclaration, { declared: [peopleWithState, pets] }], stored: { ...firstDeclaration.rows, people: firstDeclaration.rows.people.map((row) => ({ ...row, note: null, state: 'open' })) } },
    { label: 'adds a required column without a default while its table holds no row', steps: [{ declared: [people] }, { declared: [peopleWithOwner], rows: { people: [{ id: 'p', label: 'Parent', rank: 1, owner: 'o' }] } }], stored: { people: [{ id: 'p', label: 'Parent', rank: 1, owner: 'o' }] } },
    {
        label: 'retypes a column declared for retype keeping its values',
        steps: [firstDeclaration, { declared: [peopleRankRetyped, pets], rows: { people: [{ id: 'r', label: 'Third', rank: 2.5 }] } }],
        stored: { ...firstDeclaration.rows, people: [...firstDeclaration.rows.people, { id: 'r', label: 'Third', rank: 2.5 }] },
    },
    {
        label: 'keeps an undeclared column and its values while it retypes another column',
        steps: [{ declared: [peopleWithNote], rows: { people: [{ id: 'p', label: 'Parent', rank: 1, note: 'kept' }] } }, { declared: [peopleRankRetyped] }],
        stored: { people: [{ id: 'p', label: 'Parent', rank: 1, note: 'kept' }] },
        undeclared: { ...nothingUndeclared, columns: [{ table: 'people', column: 'note' }] },
    },
    { label: 'replaces a retired column with a new column of its name, holding no old value', steps: [{ declared: [peopleWithNote], rows: { people: [{ id: 'p', label: 'Parent', rank: 1, note: 'old' }] } }, { declared: [peopleNoteReplaced] }], stored: { people: [{ id: 'p', label: 'Parent', rank: 1, note: null }] } },
    {
        label: 'keeps a column added under a retired name when the retiring declaration runs again',
        steps: [{ declared: [peopleWithNote] }, { declared: [peopleNoteReplaced], rows: { people: [{ id: 'p', label: 'Parent', rank: 1, note: 7 }] } }, { declared: [peopleNoteRetired] }],
        stored: { people: [{ id: 'p', label: 'Parent', rank: 1, note: 7 }] },
        undeclared: { ...nothingUndeclared, columns: [{ table: 'people', column: 'note' }] },
    },
] as const;

const refusals = [
    { label: 'a required column without default on a table holding rows', declared: [peopleWithOwner, pets], findings: [{ table: 'people', columns: ['owner'], option: 'defaults' }] },
    { label: 'a changed column definition not declared for retype', declared: [peopleLabelRetyped, pets], findings: [{ table: 'people', columns: ['label'], option: 'retype' }] },
] as const;

const valid = { ratio: 0.5, positive: 1, code: 'ab', nonEmpty: 'a', asciiTag: 'abc', state: 'open', level: 1, step: 5, slug: 'abc', shout: 'ABC', count: 1, since: '2026-06-01T00:00:00.000Z', wide: 0 };

const bounds = [
    { field: 'ratio', accepted: 1, invalidValue: 1.5 },
    { field: 'ratio', accepted: 0, invalidValue: -0.5 },
    { field: 'positive', accepted: 0.5, invalidValue: 0 },
    { field: 'code', accepted: '😀😀', invalidValue: '😀😀😀' },
    { field: 'code', accepted: 'a', invalidValue: '' },
    { field: 'nonEmpty', accepted: 'x', invalidValue: '' },
    { field: 'asciiTag', accepted: 'abc', invalidValue: 'abcd' },
    { field: 'state', accepted: 'closed', invalidValue: 'archived' },
    { field: 'level', accepted: 2, invalidValue: 3 },
    { field: 'step', accepted: 10, invalidValue: 7 },
    { field: 'slug', accepted: 'straße', invalidValue: 'Straße' },
    { field: 'shout', accepted: 'ÉTÉ', invalidValue: 'Été' },
    { field: 'count', accepted: Number.MAX_SAFE_INTEGER, invalidValue: Number.MAX_SAFE_INTEGER + 1 },
    { field: 'count', accepted: Number.MIN_SAFE_INTEGER, invalidValue: Number.MIN_SAFE_INTEGER - 1 },
    { field: 'since', accepted: '2026-01-01T00:00:00.000Z', invalidValue: '2025-12-31T23:59:59.999Z' },
    { field: 'wide', accepted: 7, invalidValue: 8 },
    { field: 'wide', accepted: -7, invalidValue: -8 },
] as const;

// --- [TESTS] ---------------------------------------------------------------------------

const reconciliationCases = {
    releases: {
        name: 'keeps each value under its column and settles in one reconcile through any releases',
        arbitraries: { releases: Schema.NonEmptyArray(Release).check(Schema.isMinLength(3), Schema.isMaxLength(5)) },
        run: Effect.fnUntraced(function* ({ releases, command = Function.identity }: { readonly releases: readonly (typeof Release.Type)[]; readonly command?: Command }) {
            const [sql, { ddl }] = yield* Effect.all([SqlClient.SqlClient, SqlDialect]);
            const linked = ddl.mergeTree === undefined;
            const parent = Table.make('parent', { id: Schema.Int });
            yield* Database.make({ tables: [parent] }).reconcile();
            yield* command(sql`INSERT INTO parent (id) VALUES (1)`);
            yield* Effect.reduce(
                releases,
                (): Released => ({ table: 'first', columns: [], extras: [], handmade: [], retired: [], renames: [], rows: [] }),
                Effect.fnUntraced(function* (previous, change) {
                    const { renamed, ...next } = release(previous, { ...change, owner: change.owner && ddl.policy !== undefined });
                    const { columns } = next;
                    const computed = columns.slice(0, next.extras.includes('computed') ? 1 : 0);
                    const owner = next.extras.includes('owner');
                    const texts = columns.filter(({ kind }) => kind === 'text' || kind === 'state').map(Struct.get('name'));
                    const links = columns.filter(({ kind }) => linked && kind === 'link').map(Struct.get('name'));
                    const fields = Record.fromEntries([
                        ['id', Schema.Int],
                        ...columns.map(({ name, kind, required }) => [name, required ? released[kind] : Schema.NullOr(released[kind])] as const),
                        ...computed.map(() => ['computed', Schema.BooleanFromBit] as const),
                        ...(owner ? [['owner', Schema.String] as const] : []),
                    ]);
                    const table = Table.make(next.table, fields, {
                        previousNames: renamed,
                        retired: next.retired,
                        retype: [...columns.map(Struct.get('name')), ...next.extras],
                        indexes: columns.filter(({ index }) => index !== 'none').map(({ name, index }) => ({ columns: [name] as const, ...(linked && index === 'partial' && { where: { [name]: { not: null } } }) })),
                        retiredIndexes: [...names, 'fts', 'search'].map((name) => [name] as const),
                        references: links.map((name) => ({ columns: [name] as const, table: parent })),
                        generated: Record.fromIterableWith(computed, ({ name }) => ['computed', { where: { [name]: { not: null } } }]),
                        ...(next.table !== previous.table && { renamedFrom: previous.table }),
                        ...(owner && { defaults: { owner: 'nobody' }, tenant: { column: 'owner', setting: 'app.owner' } }),
                        ...(ddl.fulltext !== undefined && change.searched && Array.isReadonlyArrayNonEmpty(texts) && { fulltext: { columns: [texts[0]] as const, tokenizer: Table.Tokenizer.Trigram() } }),
                    });
                    const database = Database.make({ tables: [parent, table] });
                    yield* database.reconcile();
                    const {
                        undeclared: { indexes, ...undeclared },
                        ...planned
                    } = yield* database.plan();
                    const rowId = previous.rows.length;
                    const read = yield* table.select({}, { order: ['id'] });
                    assert.deepStrictEqual<unknown>(
                        { read, pending: Struct.pick(planned, ['statements', 'concurrent']), undeclared, indexes: Array.sort(indexes, Order.String) },
                        {
                            read: previous.rows.map((row, id) => ({ id, ...Record.fromIterableWith(columns, ({ name, key }) => [name, row.get(key) ?? null]), ...Record.fromIterableWith(computed, ({ key }) => ['computed', row.has(key)]), ...(owner && { owner: 'nobody' }) })),
                            pending: { statements: [], concurrent: [] },
                            undeclared: Struct.omit(nothingUndeclared, ['indexes']),
                            indexes: Array.sort(next.handmade.map(Struct.get('name')), Order.String),
                        },
                    );
                    const row = new Map(columns.map(({ key, kind }) => [key, { text: `${key} of ${rowId}`, state: rowId % 2 === 0 ? 'even' : 'odd', whole: key + rowId, real: key + rowId, link: 1 }[kind]]));
                    yield* command(sql`INSERT INTO ${sql(next.table)} ${sql.insert({ id: rowId, ...Record.fromIterableWith(columns, ({ name, key }) => [name, row.get(key) ?? null]) })}`);
                    const handmade = linked && change.handmade && Array.isReadonlyArrayNonEmpty(columns) ? [{ name: `handmade_${rowId}`, key: columns[0].key, column: columns[0].name }] : [];
                    yield* Effect.forEach(handmade, ({ name, column }) => sql`CREATE INDEX ${sql(name)} ON ${sql(next.table)} (${sql(column)})`, { discard: true });
                    return { ...next, handmade: [...next.handmade, ...handmade.map(Struct.pick(['name', 'key']))], rows: [...previous.rows, row] };
                }),
            );
        }),
    },

    register(
        it: Vitest.MethodsNonLive<SqlDialect | SqlClient.SqlClient>,
        { command = Function.identity, runs = 12, isolated, ...dialect }: { readonly tables: Effect.Effect<readonly unknown[], SqlError.SqlError, SqlClient.SqlClient>; readonly fault: (error: unknown) => unknown; readonly check: unknown; readonly command?: Command; readonly isolated: number; readonly runs?: number },
    ) {
        const arbitrary = { runs, concurrency: isolated };
        const reconcileStep = ({ declared, ...step }: (typeof transitions)[number]['steps'][number]) =>
            SqlClient.SqlClient.use((sql) =>
                Effect.tap(Database.make({ tables: declared, retired: 'retired' in step ? step.retired : [] }).reconcile(), () =>
                    Effect.forEach(Record.toEntries<string, Array.NonEmptyReadonlyArray<Record<string, unknown>>>('rows' in step ? step.rows : {}), ([table, rows]) => command(sql`INSERT INTO ${sql(table)} ${sql.insert(rows)}`), { discard: true }),
                ),
            );

        it.effect.each(transitions)(
            '$label',
            Effect.fnUntraced(function* (transition) {
                const { steps, stored } = transition;
                const tables = Array.sort(Object.keys(stored), Order.String);
                const reports = yield* Effect.forEach(steps, reconcileStep);
                const observed = yield* Effect.all(Record.fromIterableWith(tables, (table) => [table, selectAll(table)]));
                assert.deepStrictEqual({ tables: yield* dialect.tables, stored: observed, undeclared: Array.lastNonEmpty(reports) }, { tables, stored, undeclared: 'undeclared' in transition ? transition.undeclared : nothingUndeclared });
            }),
        );

        it.effect.each(refusals)(
            'refuses $label and changes nothing',
            Effect.fnUntraced(function* ({ declared, findings }) {
                yield* reconcileStep(firstDeclaration);
                const failure = yield* Effect.flip(Database.make({ tables: declared }).reconcile());
                assertInstanceOf(failure, DatabaseError);
                assert.deepStrictEqual({ findings: failure.reason.findings.map(Struct.omit(['detail'])), tables: yield* dialect.tables, people: yield* selectAll('people'), pets: yield* selectAll('pets') }, { findings, tables: ['people', 'pets'], ...firstDeclaration.rows });
            }),
        );

        it.effect(
            'stores each value on the accepted side of a declared column bound and refuses the value past it',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [bounded] }).reconcile();
                const validRows = Array.map(bounds, ({ field, accepted }, index) => ({ ...valid, id: `ok-${index}`, [field]: accepted }));
                yield* command(sql`INSERT INTO bounded ${sql.insert(validRows)}`);
                const faults = yield* Effect.forEach(bounds, ({ field, invalidValue }, index) => Effect.map(Effect.flip(command(sql`INSERT INTO bounded ${sql.insert({ ...valid, id: `bad-${index}`, [field]: invalidValue })}`)), (error) => ({ field, invalidValue, fault: dialect.fault(error) })));
                assert.deepStrictEqual(
                    faults,
                    bounds.map(({ field, invalidValue }) => ({ field, invalidValue, fault: dialect.check })),
                );
                assert.sameDeepMembers([...(yield* sql`SELECT id FROM bounded`)], validRows.map(Struct.pick(['id'])));
            }),
        );

        it.effect(
            'stores numeric and text unions in columns that refuse a member of neither',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const row = { id: 'a', real: 2.5, whole: 2, text: 'hello' };
                yield* Database.make({ tables: [unions] }).reconcile();
                yield* command(sql`INSERT INTO unions ${sql.insert(row)}`);
                const textInReal = yield* Effect.flip(command(sql`INSERT INTO unions ${sql.insert({ ...row, id: 'b', real: 'not-a-number' })}`));
                const unsafeWhole = yield* Effect.flip(command(sql`INSERT INTO unions ${sql.insert({ ...row, id: 'c', whole: Number.MAX_SAFE_INTEGER + 1 })}`));
                assert.deepStrictEqual({ textInReal: textInReal._tag, unsafeWhole: dialect.fault(unsafeWhole), stored: yield* selectAll('unions') }, { textInReal: 'SqlError', unsafeWhole: dialect.check, stored: [row] });
            }),
        );

        it.effect(
            'plans statements for an empty store without executing them',
            Effect.fnUntraced(function* () {
                const { statements } = yield* Database.make({ tables: firstDeclaration.declared }).plan();
                assert.isNotEmpty(statements);
                assert.deepStrictEqual(yield* dialect.tables, []);
            }),
        );

        it.effect(
            'finishes concurrent reconciles of one database with nothing left to plan',
            Effect.fnUntraced(function* () {
                const database = Database.make({ tables: firstDeclaration.declared });
                yield* Effect.all(Array.replicate(database.reconcile(), 4), { concurrency: 'unbounded' });
                assert.deepStrictEqual({ tables: yield* dialect.tables, pending: yield* planOf(database) }, { tables: ['people', 'pets'], pending: { statements: [], concurrent: [] } });
            }),
        );

        it.effect.prop(
            'plans nothing after reconciling any generated declaration',
            { shape: TableShapes },
            Effect.fnUntraced(function* ({ shape }) {
                const database = Database.make({
                    tables: Array.map(shape, ({ columns }, table) =>
                        Table.make(`t${table}`, Record.fromEntries([['id', Schema.String], ...columns.map(({ kind, nullable }, column) => [`c${column}`, nullable ? Schema.NullOr(kinds[kind]) : kinds[kind]] as const)]), {
                            indexes: columns.flatMap(({ indexed }, column) => (indexed ? [{ columns: [`c${column}`] as const }] : [])),
                        }),
                    ),
                });
                yield* database.reconcile();
                assert.deepStrictEqual({ pending: yield* planOf(database), undeclared: yield* database.reconcile() }, { pending: { statements: [], concurrent: [] }, undeclared: nothingUndeclared });
            }),
            { arbitrary },
        );

        const { name, arbitraries, run } = reconciliationCases.releases;
        it.effect.prop(name, arbitraries, (input) => run({ ...input, command }), { arbitrary });
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { reconciliationCases };
