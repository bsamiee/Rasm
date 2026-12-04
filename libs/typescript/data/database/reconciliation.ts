import { Array, type Cause, Duration, Effect, Equal, Function, Graph, HashSet, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { SqlClient, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import { Column } from '#/column';
import type { Engine } from '#/engine';
import { ReconcileError } from '#/error';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type Identity = typeof IdentitySchema.Type;
interface LiveColumn {
    readonly name: string;
    readonly identity: Option.Option<Identity>;
}
interface LiveTable extends LiveColumn {
    readonly columns: readonly LiveColumn[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string }[];
}
type DdlEngine = Omit<Engine['Service'], 'names' | 'plan'>;
interface ColumnDefinition {
    readonly column: Column;
    readonly type: string;
    readonly check: Option.Option<{ readonly name: string; readonly parts: readonly string[]; readonly condition: Statement.Fragment; readonly text: Statement.Fragment }>;
    readonly defaultSql: Option.Option<string>;
    readonly identity: Identity;
    readonly digest: string;
    readonly comment: ReturnType<DdlEngine['comment']>;
    readonly written: (held: Identity) => Statement.Fragment;
    readonly text: Statement.Fragment;
}
interface TableLink {
    readonly name: string;
    readonly parts: readonly string[];
    readonly columns: Array.NonEmptyReadonlyArray<string>;
    readonly target: string;
    readonly onDelete: Table['references'][number]['onDelete'];
    readonly text: Statement.Fragment;
}
type TableIndex = ReturnType<NonNullable<DdlEngine['fulltext']>>['indexes'][number] & { readonly declared: Option.Option<Table['indexes'][number]> };
interface CreateOptions {
    readonly target?: (name: string) => Statement.Fragment;
    readonly elements?: readonly Statement.Fragment[];
    readonly autoincrement?: boolean;
    readonly inline?: (link: { readonly name: string }) => boolean;
    readonly claimed?: { readonly identity: Identity; readonly fields: readonly { readonly definition: { readonly column: { readonly name: string } }; readonly identity: Identity }[] };
}
interface TableDdl {
    readonly table: Statement.Fragment;
    readonly staging: string;
    readonly identity: Identity;
    readonly definitions: readonly ColumnDefinition[];
    readonly links: readonly TableLink[];
    readonly indexes: readonly TableIndex[];
    readonly virtual: Option.Option<Option.Option.Value<ReturnType<NonNullable<DdlEngine['fulltext']>>['virtual']>>;
    readonly policy: Option.Option<ReturnType<NonNullable<DdlEngine['policy']>>>;
    readonly comments: readonly Statement.Statement<object>[];
    readonly create: (options?: CreateOptions) => Statement.Statement<object>;
}
interface CompiledTable {
    readonly declared: Table;
    readonly ddl: TableDdl;
}
interface DiffField<C extends LiveColumn> {
    readonly definition: ColumnDefinition;
    readonly found: Option.Option<C>;
    readonly owned: boolean;
    readonly identity: Identity;
    readonly recorded: Option.Option<Identity>;
    readonly metadata: Identity;
    readonly recordedDigest: Option.Option<string>;
}
interface TableDiff<L extends LiveTable> {
    readonly declared: Table;
    readonly ddl: TableDdl;
    readonly row: Option.Option<L>;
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
}
interface MatchedTable<L extends LiveTable> extends TableDiff<L> {
    readonly live: L;
    readonly prior: (parts: readonly string[]) => string;
    readonly retiredIndexes: readonly string[];
}
interface CreatedTable<L extends LiveTable> extends TableDiff<L> {
    readonly deferred: readonly TableLink[];
}
interface ReconcilePlan {
    readonly preamble: readonly Statement.Statement<object>[];
    readonly statements: readonly Statement.Statement<object>[];
    readonly concurrent: readonly Statement.Statement<object>[];
    readonly concurrently: Effect.Effect<void, SqlError.SqlError>;
    readonly undeclared: {
        readonly tables: readonly string[];
        readonly columns: readonly { readonly table: string; readonly column: string }[];
        readonly indexes: readonly string[];
        readonly references: readonly { readonly table: string; readonly columns: readonly string[]; readonly target: string }[];
    };
}
type PlanInput<L extends LiveTable> = Readonly<Record<'preamble' | 'opening' | 'statements' | 'concurrent', readonly Statement.Statement<object>[]>> & {
    readonly concurrently: Effect.Effect<void, SqlError.SqlError>;
    readonly findings: readonly ReconcileError['findings'][number][];
    readonly replaced: readonly string[];
    readonly populated: readonly string[];
    readonly undeclared: Pick<ReconcilePlan['undeclared'], 'indexes' | 'references'>;
    readonly drifted: (entry: MatchedTable<L>, field: DiffField<L['columns'][number]>) => boolean;
};
interface TableContext {
    readonly sql: SqlClient.SqlClient;
    readonly engine: DdlEngine;
    readonly declared: Table;
    readonly table: Statement.Fragment;
    readonly columnsByName: Readonly<Record<string, Column>>;
    readonly constant: NonNullable<DdlEngine['constant']>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const maxIdentifierBytes = 63;
const identifierHash = { radix: 36, base: 257, modulus: 2_147_483_647 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const IdentitySchema = Schema.Struct({ origin: Schema.String, generation: Schema.Int, digest: Schema.optionalKey(Schema.String.pipe(Schema.catchDecoding(() => Effect.succeedNone))) });
const isPopulated = SqlSchema.findOne({
    Request: Schema.String,
    Result: Schema.Struct({ populated: Schema.BooleanFromBit }),
    execute: (name) => SqlClient.SqlClient.use((sql) => sql`SELECT EXISTS (SELECT 1 FROM ${sql(name)}) AS populated`),
});
class Reconciliation<L extends LiveTable = LiveTable> {
    static readonly Identity = Object.assign(IdentitySchema, { json: Schema.fromJsonString(IdentitySchema) } as const);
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
    static readonly digest = (text: string): Effect.Effect<string> => Digest.Digest.use((service) => service.digestHex(Digest.sha256, encoder.encode(text))).pipe(Effect.provide(Digest.layerWebCrypto));
    static readonly digestAll = <A>(items: readonly A[], serialize: (item: A) => string): Effect.Effect<readonly string[]> =>
        Digest.Digest.use((service) => Effect.forEach(items, (item) => service.digestHex(Digest.sha256, encoder.encode(serialize(item))), { concurrency: 'unbounded' })).pipe(Effect.provide(Digest.layerWebCrypto));
    static readonly validate = (engine: Pick<Engine['Service'], 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, catalog: Catalog) => {
        const duplicates = Record.collect(Array.groupBy(catalog.tables, Struct.get('name')), (name, group) => (group.length > 1 ? ReconcileError.unsupported(name, 'duplicateTable', group.flatMap(Struct.get('key'))) : [])).flat();
        return ReconcileError.raise([...duplicates, ...catalog.tables.flatMap((table) => validateTable(engine, table))]);
    };
    static readonly ddl = (sql: SqlClient.SqlClient, engine: DdlEngine, catalog: Catalog): Effect.Effect<readonly CompiledTable[]> =>
        Digest.Digest.use((service) => {
            const hash = (text: string) => service.digestHex(Digest.sha256, encoder.encode(text));
            return Effect.forEach(catalog.tables, (declared) => compileTable(sql, engine, catalog, declared, hash), { concurrency: 'unbounded' });
        }).pipe(Effect.provide(Digest.layerWebCrypto));
    static readonly diff = <T extends LiveTable>(sql: SqlClient.SqlClient, engine: Pick<Engine['Service'], 'rename'>, catalog: Catalog, ddl: readonly CompiledTable[], observed: readonly T[]): Reconciliation<T> => new Reconciliation(sql, engine, catalog, ddl, observed);

    readonly created: readonly CreatedTable<L>[];
    readonly matched: readonly MatchedTable<L>[];
    readonly removed: readonly string[];
    readonly kept: readonly L[];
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
        const entries = located.found.map((entry) => diffTable(entry));
        const [matchedRows, unordered] = Array.partition(entries, (entry) => (Option.isSome(entry.row) ? Result.succeed({ ...entry, live: entry.row.value }) : Result.fail(entry)));
        const matched: readonly MatchedTable<L>[] = matchedRows.map((entry) => ({
            ...entry,
            prior: (parts) => Reconciliation.identifier([entry.live.name, ...parts.map(entry.original)]),
            retiredIndexes: entry.declared.retired.indexes.map((parts) => Reconciliation.identifier([entry.live.name, ...parts])),
        }));
        const removed = located.retiring.map(Struct.get('name'));
        const accountedTables = new Set([...removed, ...located.claimed.map(Struct.get('name'))]);
        this.created = orderCreated(unordered);
        this.matched = matched;
        this.removed = removed;
        this.kept = observed.filter(({ name }) => !accountedTables.has(name));
        this.populated = Effect.filter(
            matched.filter(({ required }) => Array.isReadonlyArrayNonEmpty(required)).map(({ live }) => live.name),
            (name) => Effect.map(isPopulated(name), Struct.get('populated')),
        ).pipe(Effect.provideService(SqlClient.SqlClient, sql));
        this.#byLiveName = new Map(matched.map((entry) => [entry.live.name, entry]));
    }

    resolveTarget(live: string): { readonly name: string; readonly renamed: (name: string) => string } {
        return UndefinedOr.match(this.#byLiveName.get(live), { onUndefined: () => ({ name: live, renamed: Function.identity<string> }), onDefined: ({ declared, renamed }) => ({ name: declared.name, renamed }) });
    }

    plan(parts: PlanInput<L>): Effect.Effect<ReconcilePlan, ReconcileError> {
        const replacedSet = new Set(parts.replaced);
        const populatedSet = new Set(parts.populated);
        const removedSet = new Set(this.removed);
        const dropped = new Set([...this.removed, ...parts.replaced]);
        const all = [
            ...this.matched.flatMap(({ live, declared, required }) => ReconcileError.required(declared.name, populatedSet.has(live.name) ? required.map(({ column }) => column.name) : [])),
            ...this.matched.flatMap((entry) => collectRetypes(entry, parts.drifted)),
            ...this.kept.flatMap((row) => row.references.flatMap(({ columns: linked, target }) => ReconcileError.retainedReference(row.name, dropped.has(target) ? linked : [], target))),
            ...this.matched.flatMap((entry) => collectRetainedReferences(entry, removedSet)),
            ...parts.findings,
        ];
        const planned: ReconcilePlan = {
            preamble: parts.preamble,
            statements: [
                ...parts.opening,
                ...this.removed.map((name) => this.#sql`DROP TABLE ${this.#sql(name)}`),
                ...this.matched.filter(({ live, declared }) => live.name !== declared.name).map(({ live, ddl: { table } }) => this.#engine.rename(this.#sql, live.name, table)),
                ...this.matched.flatMap(({ live, ddl: { table }, renames }) => (replacedSet.has(live.name) ? [] : renames.map(({ from, to }) => this.#sql`ALTER TABLE ${table} RENAME COLUMN ${this.#sql(from)} TO ${this.#sql(to)}`))),
                ...parts.statements,
            ],
            concurrent: parts.concurrent,
            concurrently: parts.concurrently,
            undeclared: { tables: this.kept.map(Struct.get('name')), columns: this.matched.flatMap(({ declared, retained }) => retained.map(({ name }) => ({ table: declared.name, column: name }))), ...parts.undeclared },
        };
        return Effect.as(ReconcileError.raise(all), planned);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALIDATION]

const validateTable = (engine: Pick<Engine['Service'], 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, table: Table) => {
    const { name: owner, key, references, columns, indexes, tenant, search, mergeTree } = table;
    const all = Object.values(columns);
    const linked = new Set([...key, ...references.flatMap(Struct.get('columns'))]);
    const whereConditions = [...indexes.flatMap(Struct.get('where')), ...all.flatMap(({ generated }) => Option.toArray(Option.filter(generated, Column.Generated.$is('Where'))).flatMap(Struct.get('where')))];
    const conditionsByColumn = Map.groupBy(whereConditions, Struct.get('column'));
    const invalidColumns = all
        .filter((entry) => {
            const values = [...Option.toArray(entry.default), ...(conditionsByColumn.get(entry.name) ?? []).flatMap(({ values: listed }) => Option.getOrElse(listed, Array.empty))];
            return entry.refusals.includes('invalid') || values.some((value) => Option.isNone(Schema.decodeOption(entry.schema)(value)));
        })
        .map(Struct.get('name'));
    const duplicateNames = Record.collect(Array.groupBy(all, Struct.get('name')), (name, group) => (group.length > 1 ? [name] : [])).flat();
    const renamedColumns = Array.filterMap(all, (entry) => Option.match(entry.renamedFrom, { onNone: () => Result.failVoid, onSome: (alias) => Result.succeed({ alias, name: entry.name }) }));
    const duplicateAliases = Record.collect(Array.groupBy(renamedColumns, Struct.get('alias')), (_, group) => (group.length > 1 ? group.map(Struct.get('name')) : [])).flat();
    const duplicateIndexes = Record.collect(
        Array.groupBy(indexes, ({ parts }) => Reconciliation.identifier([owner, ...parts])),
        (_, group) => (group.length > 1 ? group.flatMap(({ keys }) => keys.map(Struct.get('column'))) : []),
    ).flat();
    const referenceArity = references.filter(({ columns: cols, key: targetKey }) => cols.length !== targetKey.length).flatMap(Struct.get('columns'));
    const mergeTreeColumns = [...Option.toArray(mergeTree.expires).map(Struct.get('column')), ...Option.toArray(mergeTree.version), ...Object.keys(mergeTree.codecs)];
    const invalidExpiry = Option.toArray(Option.filter(mergeTree.expires, ({ after }) => !Duration.isFinite(after) || !Duration.isGreaterThan(after, Duration.zero))).map(Struct.get('column'));
    return [
        ...ReconcileError.unsupported(owner, 'duplicateColumn', [...duplicateNames, ...duplicateAliases]),
        ...ReconcileError.unsupported(owner, 'duplicateIndex', duplicateIndexes),
        ...ReconcileError.unsupported(owner, 'referenceArity', referenceArity),
        ...ReconcileError.unsupported(owner, 'unbounded', all.filter(({ refusals }) => refusals.includes('unbounded')).map(Struct.get('name'))),
        ...ReconcileError.unsupported(owner, 'mixed', all.filter(({ refusals }) => refusals.includes('mixed')).map(Struct.get('name'))),
        ...ReconcileError.unsupported(owner, 'generatedKey', all.filter(({ name, generated }) => Option.isSome(generated) && linked.has(name)).map(Struct.get('name'))),
        ...ReconcileError.unsupported(owner, 'invalid', invalidColumns),
        ...(engine.policy === undefined
            ? ReconcileError.unsupported(
                  owner,
                  'tenant',
                  Option.toArray(tenant).map(({ column }) => column.name),
              )
            : []),
        ...(engine.fulltext === undefined
            ? ReconcileError.unsupported(
                  owner,
                  'fulltext',
                  Option.toArray(search).flatMap(({ columns: searched }) => searched.map(Struct.get('name'))),
              )
            : []),
        ...(engine.mergeTree === true ? ReconcileError.unsupported(owner, 'mergeTreeExpires', invalidExpiry) : ReconcileError.unsupported(owner, 'mergeTree', mergeTreeColumns)),
        ...engine.refusals(table),
    ];
};

// --- [DDL]

const formatDefaultConstant = ({ kind }: Column, value: string | number) => (kind === 'integer' || kind === 'real' || kind === 'boolean' ? `${value}` : Reconciliation.literal(`${value}`));
const formatBound = ({ sql, engine, constant }: TableContext, entry: Column, subject: Statement.Fragment) =>
    Column.Bound.$match({
        Compare: ({ op, value, subject: measured }) => {
            const target = measured === 'codePoints' ? engine.codePoints(sql, subject) : subject;
            if (typeof value === 'number') {
                return sql.join(' ', false)([target, op, `${value}`]);
            }
            const limit = value instanceof Date ? Reconciliation.literal(value.toISOString()) : constant(entry, value.toString());
            return sql.join(' ', false)([target, op, limit]);
        },
        MultipleOf: ({ divisor }) => sql.join(' ', false)([subject, '%', `${divisor}`, '= 0']),
        Cased: ({ case: casing }) => engine.cased(sql, subject, casing),
    });
const buildCheck = (context: TableContext, entry: Column, subject: Statement.Fragment): Option.Option<{ readonly condition: Statement.Fragment; readonly text: Statement.Fragment }> => {
    if (Option.isSome(entry.generated)) {
        return Option.none();
    }
    const { sql, engine, constant } = context;
    const clauses = [
        ...(Array.isReadonlyArrayNonEmpty(entry.literals) ? [sql`${subject} IN (${sql.literal(entry.literals.map((value) => constant(entry, value)).join(', '))})`] : []),
        ...(entry.kind === 'integer' && !entry.textual ? [sql`${subject} BETWEEN ${sql.literal((-Number.MAX_SAFE_INTEGER).toString())} AND ${sql.literal(Number.MAX_SAFE_INTEGER.toString())}`] : []),
        ...entry.bounds.map(formatBound(context, entry, subject)),
        ...engine.domain(sql, subject, entry.kind),
    ];
    if (Array.isReadonlyArrayEmpty(clauses)) {
        return Option.none();
    }
    const condition = sql.join(' AND ', false)(clauses);
    return Option.some({ condition, text: sql`CHECK (${condition})` });
};
const formatGenerated = (context: TableContext, entry: Column): Option.Option<Statement.Fragment> =>
    Option.map(entry.generated, Column.Generated.$match({ Path: (spec) => context.engine.generatedExpression(context.sql, entry, spec), Where: ({ where }) => context.sql.join(' AND ', false)(where.map((condition) => formatPredicate(context, condition))) }));
const resolveOperand = (context: TableContext, name: string): Statement.Fragment => {
    const {
        sql,
        engine: { indexExpression },
        columnsByName,
    } = context;
    if (indexExpression === undefined) {
        return sql`${sql(name)}`;
    }
    const expression = Option.flatMap(Record.get(columnsByName, name), (entry) => formatGenerated(context, entry));
    return Option.match(expression, { onNone: () => sql`${sql(name)}`, onSome: (fragment) => indexExpression(sql, fragment) });
};
const formatPredicate = (context: TableContext, { column: name, negated, values }: Table['indexes'][number]['where'][number]): Statement.Fragment => {
    const { sql, columnsByName, constant } = context;
    const operand = resolveOperand(context, name);
    if (Option.isNone(values)) {
        return sql.join(' ', false)([operand, negated ? 'IS NOT NULL' : 'IS NULL']);
    }
    const formatValue = Option.match(Record.get(columnsByName, name), {
        onNone: () => (value: string | number) => (typeof value === 'number' ? `${value}` : Reconciliation.literal(value)),
        onSome: (column) => (value: string | number) => constant(column, value),
    });
    const membership = sql`${operand} IN (${sql.literal(values.value.map(formatValue).join(', '))})`;
    return negated ? sql`(${membership}) IS NOT TRUE` : membership;
};
const buildTableLinks = (sql: SqlClient.SqlClient, { name: owner, references }: Table, target: (name: string) => Statement.Fragment) => {
    const spaced = sql.join(' ', false);
    const list = (columns: readonly string[]) => sql.csv(columns.map((column) => sql`${sql(column)}`));
    return references.map(({ columns, target: parent, key: parentKey, onDelete }) => {
        const parts = [...columns, 'fkey'];
        return { name: Reconciliation.identifier([owner, ...parts]), parts, columns, target: parent, onDelete, text: spaced(['FOREIGN KEY', sql`(${list(columns)})`, 'REFERENCES', target(parent), sql`(${list(parentKey)})`, `ON DELETE ${onDelete}`]) };
    });
};
const compileColumn = (context: TableContext, entry: Column, hash: (text: string) => Effect.Effect<string>): Effect.Effect<ColumnDefinition> => {
    const {
        sql,
        engine,
        declared: { name: owner },
        constant,
    } = context;
    const type = engine.type(entry);
    const defaultSql = Option.map(entry.default, (value) => constant(entry, value));
    const name = sql`${sql(entry.name)}`;
    const generatedExpression = formatGenerated(context, entry);
    const checkParts = [entry.name, 'check'];
    const checkName = { name: Reconciliation.identifier([owner, ...checkParts]), parts: checkParts };
    const check = buildCheck(context, entry, name);
    const subjectCheck = buildCheck(context, entry, sql.literal('subject'));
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
const compileIndex = (context: TableContext, index: Table['indexes'][number]): TableIndex => {
    const {
        sql,
        engine,
        declared: { name: owner },
        table,
        columnsByName,
    } = context;
    const { keys, unique, include, where, method, parts } = index;
    const name = Reconciliation.identifier([owner, ...parts]);
    const covering = engine.covering?.(sql, unique, include) ?? { keys: [], clause: [] };
    const columns = keys.map(({ column, casefold }) => {
        const opclass = Option.flatMap(Record.get(columnsByName, column), ({ kind }) => engine.opclass?.(method, kind) ?? Option.none());
        return {
            text: sql.join(' ', false)([casefold ? engine.casefold(sql, column) : resolveOperand(context, column), ...Option.toArray(opclass).map(Struct.get('name'))]),
            extensions: Option.toArray(opclass).flatMap(Struct.get('extensions')),
        };
    });
    const keyList = sql.csv([...columns.map(Struct.get('text')), ...covering.keys]);
    const filterClause = Array.isReadonlyArrayNonEmpty(where) ? [sql`WHERE ${sql.join(' AND ', false)(where.map((condition) => formatPredicate(context, condition)))}`] : [];
    const text = (modifiers: readonly string[], on: Statement.Fragment = table) => sql`${sql.join(' ', false)(['CREATE', ...(unique ? ['UNIQUE'] : []), 'INDEX', ...modifiers, sql`${sql(name)}`, 'ON', on, ...(method === 'btree' ? [] : ['USING', method]), sql`(${keyList})`, ...covering.clause, ...filterClause])}`;
    return { name, parts, extensions: Array.dedupe(columns.flatMap(Struct.get('extensions'))), configuration: Option.none(), text, declared: Option.some(index) };
};
const compileCreateTable = ({ sql, engine, declared }: TableContext, identity: Identity, definitions: readonly ColumnDefinition[], { target = (name: string) => sql`${sql(name)}`, elements = [], autoincrement = false, inline = Function.constTrue, claimed = { identity, fields: [] } }: CreateOptions = {}) => {
    const stamps = new Map(claimed.fields.map((field) => [field.definition.column.name, field.identity]));
    const columns = definitions.map((definition) => definition.written(stamps.get(definition.column.name) ?? definition.identity));
    const primary = sql`PRIMARY KEY (${sql.csv(declared.key.map((column) => sql`${sql(column)}`))}${autoincrement ? sql.literal(' AUTOINCREMENT') : sql.literal('')})`;
    const formatConstraint = engine.constraint;
    const constraints =
        formatConstraint === undefined
            ? []
            : buildTableLinks(sql, declared, target)
                  .filter(inline)
                  .map(({ name, text }) => formatConstraint(sql, name, text));
    const marked = engine.comment(sql, declared.name, claimed.identity);
    return sql`${sql.join(' ', false)([sql`CREATE TABLE ${target(declared.name)}${marked.inline ?? sql.literal('')} (${sql.csv([...columns, ...elements, primary, ...constraints])})${engine.suffix?.(sql, declared) ?? sql.literal('')}`, ...(marked.trailing ?? [])])}`;
};
const compileTable = (sql: SqlClient.SqlClient, engine: DdlEngine, catalog: Catalog, declared: Table, hash: (text: string) => Effect.Effect<string>): Effect.Effect<CompiledTable> => {
    const { name: owner, search, tenant, indexes } = declared;
    const entries = Object.values(declared.columns);
    const table = sql`${sql(owner)}`;
    const context: TableContext = { sql, engine, declared, table, columnsByName: Record.fromIterableBy(entries, Struct.get('name')), constant: engine.constant ?? formatDefaultConstant };
    const builtIndexes = indexes.filter(({ method }) => engine.methods.includes(method)).map((index) => compileIndex(context, index));
    const searched = Option.flatMap(search, (searchable) => Option.fromUndefinedOr(engine.fulltext?.(sql, owner, searchable)));
    const searchIndexes: readonly TableIndex[] = Option.toArray(searched).flatMap(({ indexes: fulltextIndexes }) => fulltextIndexes.map((index) => ({ ...index, declared: Option.none() })));
    const identity: Identity = { origin: Option.getOrElse(declared.renamedFrom, () => owner), generation: Array.countBy(catalog.retired, Equal.equals(owner)) };
    const links = buildTableLinks(sql, declared, (name) => sql`${sql(name)}`);
    const policy = Option.flatMap(tenant, ({ column, setting }) => Option.fromUndefinedOr(engine.policy?.(sql, owner, column.name, engine.type(column), setting)));
    return Effect.map(
        Effect.forEach(entries, (entry) => compileColumn(context, entry, hash), { concurrency: 'unbounded' }),
        (definitions) => ({
            declared,
            ddl: {
                table,
                staging: `${owner}__rebuild`,
                identity,
                definitions,
                links,
                indexes: [...builtIndexes, ...searchIndexes],
                virtual: Option.flatMap(searched, Struct.get('virtual')),
                policy,
                comments: [...(engine.comment(sql, owner, identity).statements?.(table, Option.none()) ?? []), ...definitions.flatMap(({ column, comment }) => comment.statements?.(table, Option.some(column.name)) ?? [])],
                create: (options?: CreateOptions) => compileCreateTable(context, identity, definitions, options),
            },
        }),
    );
};

// --- [DIFF]

const claimMatches = <A extends { readonly row: LiveColumn }, D>(items: readonly { readonly item: D; readonly choice: Option.Option<A>; readonly owned: boolean }[], candidates: readonly A[], claimed: HashSet.HashSet<string>, markOwned: boolean, matches: (item: D, candidate: A) => boolean) =>
    Array.mapAccum(items, claimed, (used, entry) => {
        if (Option.isSome(entry.choice)) {
            return [used, entry];
        }
        const pick = Array.findFirst(candidates, (candidate) => !HashSet.has(used, candidate.row.name) && matches(entry.item, candidate));
        return [Option.match(pick, { onNone: () => used, onSome: ({ row }) => HashSet.add(used, row.name) }), { ...entry, choice: pick, owned: markOwned && Option.isSome(pick) }];
    });
const matchLive = <R extends LiveColumn, D extends { readonly name: string; readonly renamedFrom: Option.Option<string>; readonly identity: Identity }>(live: readonly R[], retired: readonly string[], declared: readonly D[]) => {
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
    return { found, retiring, claimed: Array.getSomes(found.map(Struct.get('row'))) };
};
const diffTable = <L extends LiveTable>({ item: { table }, row, owned, identity, recorded }: { readonly item: { readonly table: CompiledTable }; readonly row: Option.Option<L>; readonly owned: boolean; readonly identity: Identity; readonly recorded: Option.Option<Identity> }): TableDiff<L> => {
    const live: readonly L['columns'][number][] = Option.match(row, { onNone: () => [], onSome: Struct.get('columns') });
    const claimedColumns = matchLive(
        live,
        table.declared.retired.columns,
        table.ddl.definitions.map((definition) => ({ definition, name: definition.column.name, renamedFrom: definition.column.renamedFrom, identity: definition.identity })),
    );
    const fields: readonly DiffField<L['columns'][number]>[] = claimedColumns.found.map(({ item: { definition }, row: found, owned: fieldOwned, identity: fieldIdentity, recorded: fieldRecorded }) => ({
        definition,
        found,
        owned: fieldOwned,
        identity: fieldIdentity,
        recorded: fieldRecorded,
        metadata: { ...fieldIdentity, digest: definition.digest },
        recordedDigest: Option.flatMapNullishOr(fieldRecorded, Struct.get('digest')),
    }));
    const renames = Array.filterMap(fields, ({ definition, found }) => Option.match(found, { onNone: () => Result.failVoid, onSome: ({ name }) => (name === definition.column.name ? Result.failVoid : Result.succeed({ from: name, to: definition.column.name })) }));
    const renamed = new Map(renames.map(({ from, to }) => [from, to]));
    const original = new Map(renames.map(({ from, to }) => [to, from]));
    const dropping = owned ? claimedColumns.retiring : [];
    const accounted = new Set([...dropping.map(Struct.get('name')), ...claimedColumns.claimed.map(Struct.get('name'))]);
    const missing = fields.filter(({ found }) => Option.isNone(found)).map(Struct.get('definition'));
    const added = Array.sortWith(missing, ({ column }) => Option.exists(column.generated, Column.Generated.$is('Where')), Order.Boolean);
    return {
        ...table,
        row,
        owned,
        identity,
        recorded,
        fields,
        dropping,
        retained: live.filter(({ name }) => !accounted.has(name)),
        renames,
        renamed: (name: string) => renamed.get(name) ?? name,
        original: (name: string) => original.get(name) ?? name,
        added,
        required: added.filter(({ column }) => !column.nullable && Option.isNone(column.default) && Option.isNone(column.generated)),
    };
};
const orderCreated = <L extends LiveTable>(unordered: readonly TableDiff<L>[]): readonly CreatedTable<L>[] => {
    const positions = new Map(unordered.map(({ declared }, index) => [declared.name, index]));
    const edges = unordered.flatMap((entry, child) =>
        Array.filterMap(entry.ddl.links, (link) => {
            const parent = positions.get(link.target);
            return parent === undefined || parent === child ? Result.failVoid : Result.succeed({ parent, child, link });
        }),
    );
    const buildGraph = (included: typeof edges) =>
        Graph.fromSnapshot({
            type: 'directed',
            nodes: unordered.map((data, index) => ({ index, data })),
            edges: included.map(({ parent, child, link }, index) => ({ index, source: parent, target: child, data: link })),
        });
    const components = Graph.stronglyConnectedComponents(buildGraph(edges));
    const componentOf = new Map(components.flatMap((component, group) => component.map((node) => [node, group] as const)));
    const [acyclic, cyclic] = Array.partition(edges, (edge) => (componentOf.get(edge.parent) === componentOf.get(edge.child) ? Result.fail(edge) : Result.succeed(edge)));
    const deferredByChild = Map.groupBy(cyclic, Struct.get('child'));
    return buildGraph(acyclic)
        .pipe(Graph.topo(), Graph.entries, Array.fromIterable)
        .map(([index, entry]) => ({ ...entry, deferred: (deferredByChild.get(index) ?? []).map(Struct.get('link')) }));
};
const collectRetypes = <L extends LiveTable>(entry: MatchedTable<L>, drifted: PlanInput<L>['drifted']) => {
    if (!entry.owned) {
        return [];
    }
    const moved = entry.fields.filter((field) => field.owned && !field.definition.column.retype && drifted(entry, field)).map(({ definition }) => definition.column.name);
    return ReconcileError.retype(entry.declared.name, moved);
};
const collectRetainedReferences = <L extends LiveTable>(entry: MatchedTable<L>, removedSet: ReadonlySet<string>) => {
    const declaredLinks = HashSet.fromIterable(entry.ddl.links.map(Struct.get('columns')));
    const droppingNames = new Set(entry.dropping.map(Struct.get('name')));
    return entry.live.references
        .filter(({ columns: linked, target }) => removedSet.has(target) && droppingNames.isDisjointFrom(new Set(linked)))
        .map((reference) => ({ ...reference, columns: Array.map(reference.columns, entry.renamed) }))
        .filter(({ columns: linked }) => !HashSet.has(declaredLinks, linked))
        .flatMap(({ columns: linked, target }) => ReconcileError.retainedReference(entry.declared.name, linked, target));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reconciliation };
