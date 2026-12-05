import { Array, type Cause, Duration, Effect, Equal, Filter, Function, Graph, HashSet, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { SqlClient, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import { Column } from '#/column';
import type { Engine } from '#/engine';
import { ReconciliationError } from '#/error';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type Identity = typeof IdentitySchema.Type;
interface ObservedColumn {
    readonly name: string;
    readonly identity: Option.Option<Identity>;
}
interface ObservedTable extends ObservedColumn {
    readonly columns: readonly ObservedColumn[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string }[];
}
type DdlEngine = Omit<Engine['Service'], 'names' | 'plan'>;
type ColumnDefinition = Effect.Success<ReturnType<typeof compileColumn>>;
type TableIndex = ReturnType<NonNullable<DdlEngine['fulltext']>>['indexes'][number] & { readonly declared: Option.Option<Table['indexes'][number]> };
type CompiledTable = Effect.Success<ReturnType<typeof compileTable>>;
interface DiffField<C extends ObservedColumn> {
    readonly definition: ColumnDefinition;
    readonly found: Option.Option<C>;
    readonly owned: boolean;
    readonly identity: Identity;
    readonly recorded: Option.Option<Identity>;
    readonly metadata: Identity;
    readonly recordedDigest: Option.Option<string>;
}
interface MatchedTable<L extends ObservedTable> {
    readonly declared: Table;
    readonly ddl: CompiledTable['ddl'];
    readonly live: L;
    readonly owned: boolean;
    readonly identity: Identity;
    readonly recorded: Option.Option<Identity>;
    readonly fields: readonly DiffField<L['columns'][number]>[];
    readonly dropping: readonly L['columns'][number][];
    readonly retained: readonly L['columns'][number][];
    readonly renames: readonly { readonly from: string; readonly to: string }[];
    readonly renamed: (name: string) => string;
    readonly original: (name: string) => string;
    readonly added: readonly ColumnDefinition[];
    readonly required: readonly ColumnDefinition[];
    readonly previousIdentifier: (parts: readonly string[]) => string;
    readonly retiredIndexes: readonly string[];
}
type PlanInput<L extends ObservedTable> = Readonly<Record<'preamble' | 'opening' | 'statements' | 'concurrent', readonly Statement.Statement<object>[]>> & {
    readonly concurrently: Effect.Effect<void, SqlError.SqlError>;
    readonly findings: readonly ReconciliationError['findings'][number][];
    readonly replaced: readonly string[];
    readonly populated: readonly string[];
    readonly undeclared: {
        readonly indexes: readonly string[];
        readonly references: readonly { readonly table: string; readonly columns: readonly string[]; readonly target: string }[];
    };
    readonly drifted: (entry: MatchedTable<L>, field: DiffField<L['columns'][number]>) => boolean;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const maxIdentifierBytes = 63;
const identifierHash = { radix: 36, base: 257, modulus: 2_147_483_647 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const IdentitySchema = Schema.Struct({ origin: Schema.String, generation: Schema.Int, digest: Schema.optionalKey(Schema.String.pipe(Schema.catchDecoding(() => Effect.succeedNone))) });
const identityJson = Schema.fromJsonString(IdentitySchema);
const isPopulated = SqlSchema.findOne({
    Request: Schema.String,
    Result: Schema.Struct({ populated: Schema.BooleanFromBit }),
    execute: (name) => SqlClient.SqlClient.use((sql) => sql`SELECT EXISTS (SELECT 1 FROM ${sql(name)}) AS populated`),
});
class Reconciliation<L extends ObservedTable = ObservedTable> {
    static readonly Identity = Object.assign(IdentitySchema, { json: identityJson, decode: Schema.decodeOption(identityJson) });
    static readonly literal = (text: string) => `'${text.replaceAll("'", "''")}'`;
    static readonly identifier = (parts: readonly string[]) => {
        const name = parts.join('_');
        const encoded = encoder.encode(name);
        if (encoded.length <= maxIdentifierBytes) {
            return name;
        }
        const suffix = `_${encoded.reduce((hash, byte) => (hash * identifierHash.base + byte) % identifierHash.modulus, 0).toString(identifierHash.radix)}`;
        return `${name.slice(0, encoder.encodeInto(name, new Uint8Array(maxIdentifierBytes - suffix.length)).read)}${suffix}`;
    };
    static readonly digest = (text: string): Effect.Effect<string> => withDigest((hash) => hash(text));
    static readonly digestAll = <A>(items: readonly A[], serialize: (item: A) => string): Effect.Effect<readonly string[]> => withDigest((hash) => Effect.forEach(items, Function.flow(serialize, hash), { concurrency: 'unbounded' }));
    static readonly validate = (engine: Pick<Engine['Service'], 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, catalog: Catalog) => {
        const duplicates = Map.groupBy(catalog.tables, Struct.get('name'))
            .entries()
            .filter(([, group]) => group.length > 1)
            .flatMap(([name, group]) => ReconciliationError.unsupported(name, 'duplicateTable', group.flatMap(Struct.get('key'))))
            .toArray();
        return ReconciliationError.raise([...duplicates, ...catalog.tables.flatMap((table) => validateTable(engine, table))]);
    };
    static readonly ddl = (sql: SqlClient.SqlClient, engine: DdlEngine, catalog: Catalog): Effect.Effect<readonly CompiledTable[]> => withDigest((hash) => Effect.forEach(catalog.tables, (declared) => compileTable(sql, engine, catalog, declared, hash), { concurrency: 'unbounded' }));
    static readonly diff = <T extends ObservedTable>(sql: SqlClient.SqlClient, engine: Pick<Engine['Service'], 'rename'>, catalog: Catalog, ddl: readonly CompiledTable[], observed: readonly T[]): Reconciliation<T> => new Reconciliation(sql, engine, catalog, ddl, observed);

    readonly created: ReturnType<typeof orderCreated>;
    readonly matched: readonly MatchedTable<L>[];
    readonly removed: readonly string[];
    readonly undeclaredTables: readonly L[];
    readonly populated: Effect.Effect<readonly string[], SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly #sql: SqlClient.SqlClient;
    readonly #engine: Pick<Engine['Service'], 'rename'>;
    readonly #byLiveName: ReadonlyMap<string, MatchedTable<L>>;

    private constructor(sql: SqlClient.SqlClient, engine: Pick<Engine['Service'], 'rename'>, catalog: Catalog, ddl: readonly CompiledTable[], observed: readonly L[]) {
        this.#sql = sql;
        this.#engine = engine;
        const located = matchLive(
            observed,
            catalog.retired,
            ddl.map((table) => ({ table, name: table.declared.name, renamedFrom: table.declared.renamedFrom, identity: table.ddl.identity })),
        );
        const [matchedFound, createdFound] = Array.partition(located.found, (entry) => (Option.isSome(entry.row) ? Result.succeed({ ...entry, live: entry.row.value }) : Result.fail(entry.item.table)));
        const matched = matchedFound.map(diffTable);
        const removed = located.retiring.map(Struct.get('name'));
        const accountedTables = new Set(Iterator.concat(removed, located.matched.map(Struct.get('name'))));
        this.created = orderCreated(createdFound);
        this.matched = matched;
        this.removed = removed;
        this.undeclaredTables = observed.filter(({ name }) => !accountedTables.has(name));
        this.populated = Effect.filter(
            matched.filter(({ required }) => Array.isReadonlyArrayNonEmpty(required)).map(({ live }) => live.name),
            (name) => Effect.map(isPopulated(name), Struct.get('populated')),
        ).pipe(Effect.provideService(SqlClient.SqlClient, sql));
        this.#byLiveName = new Map(matched.map((entry) => [entry.live.name, entry]));
    }

    resolveTarget(live: string): { readonly name: string; readonly renamed: (name: string) => string } {
        return UndefinedOr.match(this.#byLiveName.get(live), { onUndefined: () => ({ name: live, renamed: Function.identity<string> }), onDefined: ({ declared, renamed }) => ({ name: declared.name, renamed }) });
    }

    plan(parts: PlanInput<L>) {
        const replacedSet = new Set(parts.replaced);
        const populatedSet = new Set(parts.populated);
        const removedSet = new Set(this.removed);
        const dropped = new Set(Iterator.concat(this.removed, parts.replaced));
        const renameColumn = (table: Statement.Fragment, { from, to }: { readonly from: string; readonly to: string }) => this.#sql`ALTER TABLE ${table} RENAME COLUMN ${this.#sql(from)} TO ${this.#sql(to)}`;
        const retainedRefFindings = (row: L) => row.references.flatMap(({ columns: linked, target }) => ReconciliationError.retainedReference(row.name, dropped.has(target) ? linked : [], target));
        const all = [
            ...this.matched.flatMap(({ live, declared, required }) => ReconciliationError.required(declared.name, populatedSet.has(live.name) ? required.map(({ column }) => column.name) : [])),
            ...this.matched.flatMap((entry) => collectRetypes(entry, parts.drifted)),
            ...this.undeclaredTables.flatMap(retainedRefFindings),
            ...this.matched.flatMap((entry) => collectRetainedReferences(entry, removedSet)),
            ...parts.findings,
        ];
        const planned = {
            preamble: parts.preamble,
            statements: [
                ...parts.opening,
                ...this.removed.map((name) => this.#sql`DROP TABLE ${this.#sql(name)}`),
                ...this.matched.filter(({ live, declared }) => live.name !== declared.name).map(({ live, ddl: { table } }) => this.#engine.rename(this.#sql, live.name, table)),
                ...this.matched.flatMap(({ live, ddl: { table }, renames }) => (replacedSet.has(live.name) ? [] : renames.map((pair) => renameColumn(table, pair)))),
                ...parts.statements,
            ],
            concurrent: parts.concurrent,
            concurrently: parts.concurrently,
            undeclared: {
                tables: this.undeclaredTables.map(Struct.get('name')),
                columns: this.matched.flatMap(({ declared, retained }) => retained.map(({ name }) => ({ table: declared.name, column: name }))),
                ...parts.undeclared,
            },
        };
        return Effect.as(ReconciliationError.raise(all), planned);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const withDigest = <A>(run: (hash: (text: string) => Effect.Effect<string>) => Effect.Effect<A>): Effect.Effect<A> => Digest.Digest.use((service) => run((text) => service.digestHex(Digest.sha256, encoder.encode(text)))).pipe(Effect.provide(Digest.layerWebCrypto));

// --- [VALIDATION]

const duplicateGroups = <A, K>(items: readonly A[], key: (item: A) => K) =>
    Map.groupBy(items, key)
        .values()
        .filter((group): group is [A, ...A[]] => group.length > 1);
const validateColumnValues = (conditionsByColumn: ReadonlyMap<string, readonly Table['indexes'][number]['where'][number][]>, entry: Column): Result.Result<string, void> => {
    if (entry.refusals.includes('invalid')) {
        return Result.succeed(entry.name);
    }
    const conditionValues = (conditionsByColumn.get(entry.name) ?? []).flatMap(({ values }) => Option.getOrElse(values, Array.empty));
    const values = [...Option.toArray(entry.default), ...conditionValues];
    if (Array.isReadonlyArrayEmpty(values)) {
        return Result.failVoid;
    }
    const decode = Schema.decodeOption(entry.schema);
    return values.some((value) => Option.isNone(decode(value))) ? Result.succeed(entry.name) : Result.failVoid;
};
const validateTable = (engine: Pick<Engine['Service'], 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, table: Table) => {
    const { name: tableName, key, references, columns, indexes, tenant, search, mergeTree } = table;
    const all = Object.values(columns);
    const linked = new Set(Iterator.concat(key, references.flatMap(Struct.get('columns'))));
    const generatedConditions = all.flatMap(({ generated }) => Option.toArray(Option.filter(generated, Column.Generated.$is('Where'))).flatMap(Struct.get('where')));
    const conditionsByColumn = Map.groupBy([...indexes.flatMap(Struct.get('where')), ...generatedConditions], Struct.get('column'));
    const duplicateNames = duplicateGroups(all, Struct.get('name'))
        .map(([first]) => first.name)
        .toArray();
    const renamedColumns = Array.filterMap(all, ({ name, renamedFrom }) => (Option.isSome(renamedFrom) ? Result.succeed({ alias: renamedFrom.value, name }) : Result.failVoid));
    const duplicateAliases = duplicateGroups(renamedColumns, Struct.get('alias'))
        .flatMap((group) => group.map(Struct.get('name')))
        .toArray();
    const duplicateIndexes = duplicateGroups(indexes, ({ parts }) => Reconciliation.identifier([tableName, ...parts]))
        .flatMap((group) => group.flatMap(Struct.get('keys')))
        .map(Struct.get('column'))
        .toArray();
    const referenceArity = references.filter(({ columns: cols, key: targetKey }) => cols.length !== targetKey.length).flatMap(Struct.get('columns'));
    const mergeTreeColumns = [...Option.toArray(mergeTree.expires).map(Struct.get('column')), ...Option.toArray(mergeTree.version), ...Object.keys(mergeTree.codecs)];
    const invalidExpiry = Option.toArray(Option.filter(mergeTree.expires, ({ after }) => !Duration.isFinite(after) || !Duration.isGreaterThan(after, Duration.zero))).map(Struct.get('column'));
    const searchedColumns = Option.match(search, { onNone: Array.empty<string>, onSome: ({ columns: searched }) => searched.map(Struct.get('name')) });
    return [
        ...ReconciliationError.unsupported(tableName, 'duplicateColumn', [...duplicateNames, ...duplicateAliases]),
        ...ReconciliationError.unsupported(tableName, 'duplicateIndex', duplicateIndexes),
        ...ReconciliationError.unsupported(tableName, 'referenceArity', referenceArity),
        ...ReconciliationError.unsupported(tableName, 'unbounded', all.filter(({ refusals }) => refusals.includes('unbounded')).map(Struct.get('name'))),
        ...ReconciliationError.unsupported(tableName, 'mixed', all.filter(({ refusals }) => refusals.includes('mixed')).map(Struct.get('name'))),
        ...ReconciliationError.unsupported(tableName, 'generatedKey', all.filter(({ name, generated }) => Option.isSome(generated) && linked.has(name)).map(Struct.get('name'))),
        ...ReconciliationError.unsupported(tableName, 'invalid', Array.filterMap(all, (entry) => validateColumnValues(conditionsByColumn, entry))),
        ...(engine.policy === undefined ? ReconciliationError.unsupported(tableName, 'tenant', Option.toArray(tenant).map(({ column }) => column.name)) : []),
        ...(engine.fulltext === undefined ? ReconciliationError.unsupported(tableName, 'fulltext', searchedColumns) : []),
        ...(engine.mergeTree === true ? ReconciliationError.unsupported(tableName, 'mergeTreeExpires', invalidExpiry) : ReconciliationError.unsupported(tableName, 'mergeTree', mergeTreeColumns)),
        ...engine.refusals(table),
    ];
};

// --- [DDL]

const formatDefaultConstant = ({ kind }: Column, value: string | number) => (kind === 'integer' || kind === 'real' || kind === 'boolean' ? `${value}` : Reconciliation.literal(`${value}`));
const formatBound = (sql: SqlClient.SqlClient, engine: DdlEngine, constant: NonNullable<DdlEngine['constant']>, entry: Column, subject: Statement.Fragment) =>
    Column.Bound.$match({
        Compare: ({ op, value, subject: measured }) => {
            const target = measured === 'codePoints' ? engine.codePoints(sql, subject) : subject;
            if (typeof value === 'number') {
                return sql.join(' ', false)([target, op, `${value}`]);
            }
            return sql.join(' ', false)([target, op, constant(entry, value instanceof Date ? value.toISOString() : value.toString())]);
        },
        MultipleOf: ({ divisor }) => sql.join(' ', false)([subject, '%', `${divisor}`, '= 0']),
        Cased: ({ case: casing }) => engine.cased(sql, subject, casing),
    });
const buildCheck = (sql: SqlClient.SqlClient, engine: DdlEngine, constant: NonNullable<DdlEngine['constant']>, entry: Column, subject: Statement.Fragment): Option.Option<{ readonly condition: Statement.Fragment; readonly text: Statement.Fragment }> => {
    if (Option.isSome(entry.generated)) {
        return Option.none();
    }
    const clauses = [
        ...(Array.isReadonlyArrayNonEmpty(entry.literals) ? [sql`${subject} IN (${sql.literal(entry.literals.map((value) => constant(entry, value)).join(', '))})`] : []),
        ...(entry.kind === 'integer' && !entry.stringEncoded ? [sql`${subject} BETWEEN ${sql.literal((-Number.MAX_SAFE_INTEGER).toString())} AND ${sql.literal(Number.MAX_SAFE_INTEGER.toString())}`] : []),
        ...entry.bounds.map(formatBound(sql, engine, constant, entry, subject)),
        ...engine.domain(sql, subject, entry.kind),
    ];
    if (Array.isReadonlyArrayEmpty(clauses)) {
        return Option.none();
    }
    const condition = sql.join(' AND ', false)(clauses);
    return Option.some({ condition, text: sql`CHECK (${condition})` });
};
const formatGenerated = (sql: SqlClient.SqlClient, engine: DdlEngine, columnsByName: Readonly<Record<string, Column>>, constant: NonNullable<DdlEngine['constant']>, entry: Column): Option.Option<Statement.Fragment> =>
    Option.map(entry.generated, Column.Generated.$match({ Path: (spec) => engine.generatedExpression(sql, entry, spec), Where: ({ where }) => sql.join(' AND ', false)(where.map((condition) => formatPredicate(sql, engine, columnsByName, constant, condition))) }));
const resolveOperand = (sql: SqlClient.SqlClient, engine: DdlEngine, columnsByName: Readonly<Record<string, Column>>, constant: NonNullable<DdlEngine['constant']>, name: string): Statement.Fragment => {
    const formatIndex = engine.indexExpression;
    if (formatIndex === undefined) {
        return sql`${sql(name)}`;
    }
    const expression = Option.flatMap(Record.get(columnsByName, name), (entry) => formatGenerated(sql, engine, columnsByName, constant, entry));
    return Option.match(expression, { onNone: () => sql`${sql(name)}`, onSome: (fragment) => formatIndex(sql, fragment) });
};
const formatPredicate = (sql: SqlClient.SqlClient, engine: DdlEngine, columnsByName: Readonly<Record<string, Column>>, constant: NonNullable<DdlEngine['constant']>, { column: name, negated, values }: Table['indexes'][number]['where'][number]): Statement.Fragment => {
    const operand = resolveOperand(sql, engine, columnsByName, constant, name);
    if (Option.isNone(values)) {
        return sql.join(' ', false)([operand, negated ? 'IS NOT NULL' : 'IS NULL']);
    }
    const column = Option.getOrUndefined(Record.get(columnsByName, name));
    const formatValue = (value: string | number) => {
        if (column !== undefined) {
            return constant(column, value);
        }
        return typeof value === 'number' ? `${value}` : Reconciliation.literal(value);
    };
    const membership = sql`${operand} IN (${sql.literal(values.value.map(formatValue).join(', '))})`;
    return negated ? sql`(${membership}) IS NOT TRUE` : membership;
};
const compileForeignKeys = (sql: SqlClient.SqlClient, { name: tableName, references }: Table, target: (name: string) => Statement.Fragment) => {
    const spaced = sql.join(' ', false);
    const list = (columns: readonly string[]) => sql.csv(columns.map((column) => sql`${sql(column)}`));
    return references.map(({ columns, target: parent, key: parentKey, onDelete }) => {
        const parts = [...columns, 'fkey'];
        return { name: Reconciliation.identifier([tableName, ...parts]), parts, columns, target: parent, onDelete, text: spaced(['FOREIGN KEY', sql`(${list(columns)})`, 'REFERENCES', target(parent), sql`(${list(parentKey)})`, `ON DELETE ${onDelete}`]) };
    });
};
const compileColumn = (sql: SqlClient.SqlClient, engine: DdlEngine, declared: Table, columnsByName: Readonly<Record<string, Column>>, constant: NonNullable<DdlEngine['constant']>, entry: Column, hash: (text: string) => Effect.Effect<string>) => {
    const type = engine.type(entry);
    const defaultSql = Option.map(entry.default, (value) => constant(entry, value));
    const name = sql`${sql(entry.name)}`;
    const generatedExpression = formatGenerated(sql, engine, columnsByName, constant, entry);
    const checkParts = [entry.name, 'check'];
    const checkName = { name: Reconciliation.identifier([declared.name, ...checkParts]), parts: checkParts };
    const check = buildCheck(sql, engine, constant, entry, name);
    const subjectCheck = buildCheck(sql, engine, constant, entry, sql.literal('subject'));
    const parts = [type, ...Option.toArray(generatedExpression).map((expression) => engine.generatedClause(sql, expression)), ...(entry.nullable ? [] : ['NOT NULL']), ...Option.toArray(defaultSql).map((value) => `DEFAULT ${value}`)];
    const identity: Identity = { origin: Option.getOrElse(entry.renamedFrom, () => entry.name), generation: entry.generation };
    const [digestInput] = sql`${sql.join(' ', false)([...parts, ...Option.toArray(subjectCheck).map(Struct.get('text'))])}`.compile(true);
    const formatConstraint = engine.constraint;
    const constrained = formatConstraint === undefined ? [] : Option.toArray(check).map(({ text }) => formatConstraint(sql, checkName.name, text));
    const render = (marked: ReturnType<DdlEngine['comment']>) => sql.join(' ', false)([sql`${name}${marked.inline ?? sql.literal('')}`, ...parts, ...constrained, ...(marked.trailing ?? [])]);
    return Effect.map(hash(digestInput), (hashed) => {
        const comment = engine.comment(sql, entry.name, { ...identity, digest: hashed });
        return {
            column: entry,
            type,
            check: Option.map(check, Struct.assign(checkName)),
            defaultSql,
            identity,
            digest: hashed,
            comment,
            written: (held: Identity) => render(engine.comment(sql, entry.name, { ...held, digest: hashed })),
            text: render(comment),
        };
    });
};
const compileIndex = (sql: SqlClient.SqlClient, engine: DdlEngine, tableName: string, table: Statement.Fragment, columnsByName: Readonly<Record<string, Column>>, constant: NonNullable<DdlEngine['constant']>, index: Table['indexes'][number]): TableIndex => {
    const { keys, unique, include, where, method, parts } = index;
    const name = Reconciliation.identifier([tableName, ...parts]);
    const covering = engine.covering?.(sql, unique, include) ?? { keys: [], clause: [] };
    const columns = keys.map(({ column, casefold }) => {
        const opclass = Option.flatMap(Record.get(columnsByName, column), ({ kind }) => engine.opclass?.(method, kind) ?? Option.none());
        return {
            text: sql.join(' ', false)([casefold ? engine.casefold(sql, column) : resolveOperand(sql, engine, columnsByName, constant, column), ...Option.toArray(opclass).map(Struct.get('name'))]),
            extensions: Option.toArray(opclass).flatMap(Struct.get('extensions')),
        };
    });
    const keyList = sql.csv([...columns.map(Struct.get('text')), ...covering.keys]);
    const filterClause = Array.isReadonlyArrayNonEmpty(where) ? [sql`WHERE ${sql.join(' AND ', false)(where.map((condition) => formatPredicate(sql, engine, columnsByName, constant, condition)))}`] : [];
    const text = (modifiers: readonly string[], target?: (name: string) => Statement.Fragment) =>
        sql`${sql.join(' ', false)(['CREATE', ...(unique ? ['UNIQUE'] : []), 'INDEX', ...modifiers, sql`${sql(name)}`, 'ON', target === undefined ? table : target(tableName), ...(method === 'btree' ? [] : ['USING', method]), sql`(${keyList})`, ...covering.clause, ...filterClause])}`;
    return { name, parts, extensions: Array.dedupe(columns.flatMap(Struct.get('extensions'))), configuration: Option.none(), text, declared: Option.some(index) };
};
const compileCreateTable = (
    sql: SqlClient.SqlClient,
    engine: DdlEngine,
    declared: Table,
    identity: Identity,
    definitions: readonly ColumnDefinition[],
    {
        target = (name: string) => sql`${sql(name)}`,
        elements = [],
        autoincrement = false,
        inline = Function.constTrue,
        claimed = { identity, fields: [] },
    }: {
        readonly target?: (name: string) => Statement.Fragment;
        readonly elements?: readonly Statement.Fragment[];
        readonly autoincrement?: boolean;
        readonly inline?: (link: { readonly name: string }) => boolean;
        readonly claimed?: { readonly identity: Identity; readonly fields: readonly { readonly definition: { readonly column: { readonly name: string } }; readonly identity: Identity }[] };
    } = {},
) => {
    const stamps = new Map(claimed.fields.map((field) => [field.definition.column.name, field.identity]));
    const columns = definitions.map((definition) => definition.written(stamps.get(definition.column.name) ?? definition.identity));
    const primary = sql`PRIMARY KEY (${sql.csv(declared.key.map((column) => sql`${sql(column)}`))}${autoincrement ? sql.literal(' AUTOINCREMENT') : sql.literal('')})`;
    const formatConstraint = engine.constraint;
    const constraints =
        formatConstraint === undefined
            ? []
            : compileForeignKeys(sql, declared, target)
                  .filter(inline)
                  .map(({ name, text }) => formatConstraint(sql, name, text));
    const marked = engine.comment(sql, declared.name, claimed.identity);
    return sql`${sql.join(' ', false)([sql`CREATE TABLE ${target(declared.name)}${marked.inline ?? sql.literal('')} (${sql.csv([...columns, ...elements, primary, ...constraints])})${engine.suffix?.(sql, declared) ?? sql.literal('')}`, ...(marked.trailing ?? [])])}`;
};
const compileTable = (sql: SqlClient.SqlClient, engine: DdlEngine, catalog: Catalog, declared: Table, hash: (text: string) => Effect.Effect<string>) => {
    const { name: tableName, search, tenant, indexes } = declared;
    const entries = Object.values(declared.columns);
    const table = sql`${sql(tableName)}`;
    const columnsByName = Record.fromIterableBy(entries, Struct.get('name'));
    const constant = engine.constant ?? formatDefaultConstant;
    const builtIndexes = indexes.filter(({ method }) => engine.methods.includes(method)).map((index) => compileIndex(sql, engine, tableName, table, columnsByName, constant, index));
    const searched = Option.flatMap(search, (searchable) => Option.fromUndefinedOr(engine.fulltext?.(sql, tableName, searchable)));
    const searchIndexes: readonly TableIndex[] = Option.match(searched, { onNone: Array.empty, onSome: ({ indexes: fulltextIndexes }) => fulltextIndexes.map((index) => ({ ...index, declared: Option.none() })) });
    const identity: Identity = { origin: Option.getOrElse(declared.renamedFrom, () => tableName), generation: Array.countBy(catalog.retired, Equal.equals(tableName)) };
    const foreignKeys = compileForeignKeys(sql, declared, (name) => sql`${sql(name)}`);
    const policy = Option.flatMap(tenant, ({ column, setting }) => Option.fromUndefinedOr(engine.policy?.(sql, tableName, column.name, engine.type(column), setting)));
    return Effect.map(
        Effect.forEach(entries, (entry) => compileColumn(sql, engine, declared, columnsByName, constant, entry, hash), { concurrency: 'unbounded' }),
        (definitions) => ({
            declared,
            ddl: {
                table,
                staging: `${tableName}__rebuild`,
                identity,
                definitions,
                foreignKeys,
                indexes: [...builtIndexes, ...searchIndexes],
                virtual: Option.flatMap(searched, Struct.get('virtual')),
                policy,
                comments: [...(engine.comment(sql, tableName, identity).statements?.(table, Option.none()) ?? []), ...definitions.flatMap(({ column, comment }) => comment.statements?.(table, Option.some(column.name)) ?? [])],
                create: (options?: Parameters<typeof compileCreateTable>[5]) => compileCreateTable(sql, engine, declared, identity, definitions, options),
            },
        }),
    );
};

// --- [DIFF]

const claimMatches = <A extends { readonly row: ObservedColumn }, D>(items: readonly { readonly item: D; readonly choice: Option.Option<A>; readonly owned: boolean }[], candidates: readonly A[], claimed: HashSet.HashSet<string>, markOwned: boolean, matches: (item: D, candidate: A) => boolean) =>
    Array.mapAccum(items, claimed, (used, entry) => {
        if (Option.isSome(entry.choice)) {
            return [used, entry];
        }
        const pick = Array.findFirst(candidates, (candidate) => !HashSet.has(used, candidate.row.name) && matches(entry.item, candidate));
        return [Option.match(pick, { onNone: () => used, onSome: ({ row }) => HashSet.add(used, row.name) }), { ...entry, choice: pick, owned: markOwned && Option.isSome(pick) }];
    });
const matchLive = <R extends ObservedColumn, D extends { readonly name: string; readonly renamedFrom: Option.Option<string>; readonly identity: Identity }>(live: readonly R[], retired: readonly string[], declared: readonly D[]) => {
    const generations = Map.groupBy(retired, Function.identity);
    const [active, retiring] = Array.partition(live, (row) => {
        const { origin, generation } = Option.getOrElse(row.identity, () => ({ origin: row.name, generation: 0 }));
        return generation < (generations.get(row.name)?.length ?? 0) ? Result.fail(row) : Result.succeed({ row, origin, generation, recorded: row.identity });
    });
    const initial = declared.map((item) => ({ item, choice: Option.none<(typeof active)[number]>(), owned: false }));
    const [exactUsed, exact] = claimMatches(initial, active, HashSet.empty(), true, (item, candidate) => candidate.generation === item.identity.generation && candidate.row.name === item.name);
    const [ownedUsed, owned] = claimMatches(exact, active, exactUsed, true, (item, candidate) => candidate.generation === item.identity.generation && (Option.contains(item.renamedFrom, candidate.row.name) || candidate.origin === item.name || Option.contains(item.renamedFrom, candidate.origin)));
    const [, resolved] = claimMatches(owned, active, ownedUsed, false, (item, candidate) => candidate.row.name === item.name);
    const found = resolved.map(({ item, choice, owned: matched }) => ({
        item,
        row: Option.map(choice, Struct.get('row')),
        owned: matched,
        identity: Option.match(choice, { onNone: () => item.identity, onSome: ({ origin, generation }) => ({ origin, generation }) }),
        recorded: Option.flatMap(choice, Struct.get('recorded')),
    }));
    return { found, retiring, matched: Array.filterMap(found, Filter.fromPredicateOption(Struct.get('row'))) };
};
const diffTable = <L extends ObservedTable>({ item: { table }, live, owned, identity, recorded }: { readonly item: { readonly table: CompiledTable }; readonly live: L; readonly owned: boolean; readonly identity: Identity; readonly recorded: Option.Option<Identity> }): MatchedTable<L> => {
    const matchedColumns = matchLive(
        live.columns,
        table.declared.retired.columns,
        table.ddl.definitions.map((definition) => ({ definition, name: definition.column.name, renamedFrom: definition.column.renamedFrom, identity: definition.identity })),
    );
    const fields: readonly DiffField<L['columns'][number]>[] = matchedColumns.found.map(({ item: { definition }, row: found, owned: fieldOwned, identity: fieldIdentity, recorded: fieldRecorded }) => ({
        definition,
        found,
        owned: fieldOwned,
        identity: fieldIdentity,
        recorded: fieldRecorded,
        metadata: { ...fieldIdentity, digest: definition.digest },
        recordedDigest: Option.flatMapNullishOr(fieldRecorded, Struct.get('digest')),
    }));
    const renames = Array.filterMap(fields, ({ definition, found }) => (Option.isSome(found) && found.value.name !== definition.column.name ? Result.succeed({ from: found.value.name, to: definition.column.name }) : Result.failVoid));
    const renamed = new Map(renames.map(({ from, to }) => [from, to]));
    const original = new Map(renames.map(({ from, to }) => [to, from]));
    const dropping = owned ? matchedColumns.retiring : [];
    const accounted = new Set(Iterator.concat(dropping.map(Struct.get('name')), matchedColumns.matched.map(Struct.get('name'))));
    const missing = fields.filter(({ found }) => Option.isNone(found)).map(Struct.get('definition'));
    const added = Array.sortWith(missing, ({ column }) => Option.exists(column.generated, Column.Generated.$is('Where')), Order.Boolean);
    const originalOf = (name: string) => original.get(name) ?? name;
    return {
        ...table,
        live,
        owned,
        identity,
        recorded,
        fields,
        dropping,
        retained: live.columns.filter(({ name }) => !accounted.has(name)),
        renames,
        renamed: (name: string) => renamed.get(name) ?? name,
        original: originalOf,
        added,
        required: added.filter(({ column }) => !column.nullable && Option.isNone(column.default) && Option.isNone(column.generated)),
        previousIdentifier: (parts) => Reconciliation.identifier([live.name, ...parts.map(originalOf)]),
        retiredIndexes: table.declared.retired.indexes.map((parts) => Reconciliation.identifier([live.name, ...parts])),
    };
};
const orderCreated = (unordered: readonly CompiledTable[]): readonly (CompiledTable & { readonly deferred: readonly ReturnType<typeof compileForeignKeys>[number][] })[] => {
    const positions = new Map(unordered.map(({ declared }, index) => [declared.name, index]));
    const tableEdges = (entry: CompiledTable, child: number) =>
        Array.filterMap(entry.ddl.foreignKeys, (link) => {
            const parent = positions.get(link.target);
            return parent === undefined || parent === child ? Result.failVoid : Result.succeed({ parent, child, link });
        });
    const edges = unordered.flatMap(tableEdges);
    const buildGraph = (included: typeof edges) =>
        Graph.fromSnapshot({
            type: 'directed',
            nodes: unordered.map((data, index) => ({ index, data })),
            edges: included.map(({ parent, child, link }, index) => ({ index, source: parent, target: child, data: link })),
        });
    const componentEntries = Graph.stronglyConnectedComponents(buildGraph(edges)).flatMap((component, group) => component.map((node) => [node, group] as const));
    const componentOf = new Map(componentEntries);
    const [acyclic, cyclic] = Array.partition(edges, (edge) => (componentOf.get(edge.parent) === componentOf.get(edge.child) ? Result.fail(edge) : Result.succeed(edge)));
    const deferredByChild = Map.groupBy(cyclic, Struct.get('child'));
    const ordered = Graph.topo(buildGraph(acyclic));
    return Iterator.from(Graph.entries(ordered))
        .map(([index, entry]) => ({ ...entry, deferred: (deferredByChild.get(index) ?? []).map(Struct.get('link')) }))
        .toArray();
};
const collectRetypes = <L extends ObservedTable>(entry: MatchedTable<L>, drifted: PlanInput<L>['drifted']) =>
    entry.owned ? ReconciliationError.retype(entry.declared.name, entry.fields.filter((field) => field.owned && !field.definition.column.retype && drifted(entry, field)).map(({ definition }) => definition.column.name)) : [];
const collectRetainedReferences = <L extends ObservedTable>(entry: MatchedTable<L>, removedSet: ReadonlySet<string>) => {
    const declaredLinks = HashSet.fromIterable(entry.ddl.foreignKeys.map(Struct.get('columns')));
    const droppingNames = new Set(entry.dropping.map(Struct.get('name')));
    return entry.live.references
        .filter(({ columns: linked, target }) => removedSet.has(target) && droppingNames.isDisjointFrom(new Set(linked)))
        .map((reference) => ({ ...reference, columns: Array.map(reference.columns, entry.renamed) }))
        .filter(({ columns: linked }) => !HashSet.has(declaredLinks, linked))
        .flatMap(({ columns: linked, target }) => ReconciliationError.retainedReference(entry.declared.name, linked, target));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reconciliation };
