import { Array, type Cause, Effect, Equal, Filter, Function, Graph, HashSet, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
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
    readonly create: (options?: {
        readonly target?: (name: string) => Statement.Fragment;
        readonly elements?: readonly Statement.Fragment[];
        readonly autoincrement?: boolean;
        readonly inline?: (link: { readonly name: string }) => boolean;
        readonly claimed?: { readonly identity: Identity; readonly fields: readonly { readonly definition: { readonly column: { readonly name: string } }; readonly identity: Identity }[] };
    }) => Statement.Statement<object>;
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
    readonly stamp: Identity;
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
type PlanInput<L extends LiveTable> = Record<'preamble' | 'opening' | 'statements' | 'concurrent', readonly Statement.Statement<object>[]> & {
    readonly concurrently: Effect.Effect<void, SqlError.SqlError>;
    readonly findings: readonly ReconcileError['findings'][number][];
    readonly replaced: readonly string[];
    readonly populated: readonly string[];
    readonly undeclared: Pick<ReconcilePlan['undeclared'], 'indexes' | 'references'>;
    readonly drifted: (entry: MatchedTable<L>, field: DiffField<L['columns'][number]>) => boolean;
};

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
    static readonly Identity = Object.assign(IdentitySchema, { json: Schema.fromJsonString(IdentitySchema) });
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
    static readonly digest = (text: string) => Digest.Digest.use((service) => service.digestHex(Digest.sha256, encoder.encode(text))).pipe(Effect.provide(Digest.layerWebCrypto));
    static readonly validate = (engine: Pick<Engine['Service'], 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, catalog: Catalog) => ReconcileError.raise(catalog.tables.flatMap((table) => validateTable(engine, table)));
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
    readonly #renamedTables: readonly { readonly row: L; readonly item: { readonly table: CompiledTable } }[];
    readonly #byLiveName: ReadonlyMap<string, MatchedTable<L>>;

    private constructor(sql: SqlClient.SqlClient, engine: Pick<Engine['Service'], 'rename'>, catalog: Catalog, ddl: readonly CompiledTable[], observed: readonly L[]) {
        this.#sql = sql;
        this.#engine = engine;
        const located = claimItems(
            observed,
            catalog.retired,
            ddl.map((table) => ({ table, name: table.declared.name, renamedFrom: table.declared.renamedFrom, identity: table.ddl.identity })),
        );
        const entries: readonly TableDiff<L>[] = located.found.map(({ item: { table }, row, owned, identity, recorded }) => {
            const live: readonly L['columns'][number][] = Option.isSome(row) ? row.value.columns : [];
            const claimedColumns = claimItems(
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
                stamp: { ...fieldIdentity, digest: definition.digest },
                recordedDigest: Option.flatMapNullishOr(fieldRecorded, Struct.get('digest')),
            }));
            const renames = claimedColumns.renamed.map(({ row: current, item }) => ({ from: current.name, to: item.name }));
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
        });
        const [matchedRows, unordered] = Array.partition(entries, (entry) => (Option.isSome(entry.row) ? Result.succeed({ ...entry, live: entry.row.value }) : Result.fail(entry)));
        const matched: readonly MatchedTable<L>[] = matchedRows.map((entry) => ({
            ...entry,
            prior: (parts: readonly string[]) => Reconciliation.identifier([entry.live.name, ...parts.map(entry.original)]),
            retiredIndexes: entry.declared.retired.indexes.map((parts) => Reconciliation.identifier([entry.live.name, ...parts])),
        }));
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
        const accountedTables = new Set([...located.retiring.map(Struct.get('name')), ...located.claimed.map(Struct.get('name'))]);
        this.created = buildGraph(acyclic)
            .pipe(Graph.topo(), Graph.entries, Array.fromIterable)
            .map(([index, entry]) => ({ ...entry, deferred: (deferredByChild.get(index) ?? []).map(Struct.get('link')) }));
        this.matched = matched;
        this.removed = located.retiring.map(Struct.get('name'));
        this.kept = observed.filter(({ name }) => !accountedTables.has(name));
        this.populated = Effect.filter(
            matched.filter(({ required }) => Array.isReadonlyArrayNonEmpty(required)).map(({ live }) => live.name),
            (name) => Effect.map(isPopulated(name), Struct.get('populated')),
        ).pipe(Effect.provideService(SqlClient.SqlClient, sql));
        this.#renamedTables = located.renamed;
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
            ...this.matched.flatMap(({ live, declared, required }) => ReconcileError.finding(declared.name, populatedSet.has(live.name) ? required.map(({ column }) => column.name) : [], { _tag: 'Required' })),
            ...this.matched.flatMap((entry) => {
                if (!entry.owned) {
                    return [];
                }
                const moved = entry.fields.filter((field) => field.owned && !field.definition.column.retype && parts.drifted(entry, field)).map(({ definition }) => definition.column.name);
                return ReconcileError.finding(entry.declared.name, moved, { _tag: 'Retype' });
            }),
            ...this.kept.flatMap((row) => row.references.flatMap(({ columns: linked, target }) => ReconcileError.finding(row.name, dropped.has(target) ? linked : [], { _tag: 'RetainedReference', target }))),
            ...this.matched.flatMap((entry) => {
                const declaredLinks = HashSet.fromIterable(entry.ddl.links.map(Struct.get('columns')));
                const droppingNames = new Set(entry.dropping.map(Struct.get('name')));
                return entry.live.references
                    .filter(({ columns: linked, target }) => removedSet.has(target) && droppingNames.isDisjointFrom(new Set(linked)))
                    .map((reference) => ({ ...reference, columns: Array.map(reference.columns, entry.renamed) }))
                    .filter(({ columns: linked }) => !HashSet.has(declaredLinks, linked))
                    .flatMap(({ columns: linked, target }) => ReconcileError.finding(entry.declared.name, linked, { _tag: 'RetainedReference', target }));
            }),
            ...parts.findings,
        ];
        const planned: ReconcilePlan = {
            preamble: parts.preamble,
            statements: [
                ...parts.opening,
                ...this.removed.map((name) => this.#sql`DROP TABLE ${this.#sql(name)}`),
                ...this.#renamedTables.map(({ row, item }) => this.#engine.rename(this.#sql, row.name, item.table.ddl.table)),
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
    const whereConditions = [...indexes.flatMap(Struct.get('where')), ...all.flatMap(({ generated }) => (Option.isSome(generated) && Column.Generated.$is('Where')(generated.value) ? generated.value.where : []))];
    const conditionValuesByColumn = Map.groupBy(whereConditions, Struct.get('column'));
    const invalidColumns = all
        .filter((entry) => {
            const values = [...Option.toArray(entry.default), ...(conditionValuesByColumn.get(entry.name) ?? []).flatMap(({ values: listed }) => (Option.isSome(listed) ? listed.value : []))];
            return entry.refusals.includes('invalid') || values.some((value) => Option.isNone(Schema.decodeOption(entry.schema)(value)));
        })
        .map(Struct.get('name'));
    const mergeTreeColumns = [...Option.toArray(mergeTree.expires).map(Struct.get('column')), ...Option.toArray(mergeTree.version), ...Object.keys(mergeTree.codecs)];
    return [
        ...ReconcileError.unsupported(owner, 'unbounded', all.filter(({ refusals }) => refusals.includes('unbounded')).map(Struct.get('name'))),
        ...ReconcileError.unsupported(owner, 'mixed', all.filter(({ refusals }) => refusals.includes('mixed')).map(Struct.get('name'))),
        ...ReconcileError.unsupported(owner, 'generatedKey', all.filter(({ name, generated }) => Option.isSome(generated) && linked.has(name)).map(Struct.get('name'))),
        ...ReconcileError.unsupported(owner, 'invalid', invalidColumns),
        ...(engine.policy === undefined && Option.isSome(tenant) ? ReconcileError.unsupported(owner, 'tenant', [tenant.value.column.name]) : []),
        ...(engine.fulltext === undefined && Option.isSome(search) ? ReconcileError.unsupported(owner, 'fulltext', search.value.columns.map(Struct.get('name'))) : []),
        ...(engine.mergeTree === true ? [] : ReconcileError.unsupported(owner, 'mergeTree', mergeTreeColumns)),
        ...engine.refusals(table),
    ];
};

// --- [DDL]

const formatDefaultConstant = ({ kind }: Column, value: string | number) => (kind === 'integer' || kind === 'real' || kind === 'boolean' ? `${value}` : Reconciliation.literal(`${value}`));
const compileTable = (sql: SqlClient.SqlClient, engine: DdlEngine, catalog: Catalog, declared: Table, hash: (text: string) => Effect.Effect<string>): Effect.Effect<CompiledTable> => {
    const { name: owner, key, references, search, tenant, indexes } = declared;
    const quoted = (name: string) => sql`${sql(name)}`;
    const entries = Object.values(declared.columns);
    const byName = Record.fromIterableBy(entries, Struct.get('name'));
    const table = quoted(owner);
    const staging = `${owner}__rebuild`;
    const spaced = sql.join(' ', false);
    const conjunction = sql.join(' AND ', false);
    const list = (columns: readonly string[]) => sql.csv(columns.map(quoted));
    const label = (parts: readonly string[]) => ({ name: Reconciliation.identifier([owner, ...parts]), parts });
    const formatConstant = engine.constant ?? formatDefaultConstant;
    const formatGenerated = (entry: Column): Option.Option<Statement.Fragment> => Option.map(entry.generated, Column.Generated.$match({ Path: (spec) => engine.generatedExpression(sql, entry, spec), Where: ({ where }) => conjunction(where.map(predicate)) }));
    const resolveOperand = (name: string): Statement.Fragment => {
        if (engine.indexExpression === undefined) {
            return quoted(name);
        }
        const expression = Option.flatMap(Record.get(byName, name), formatGenerated);
        return Option.isSome(expression) ? engine.indexExpression(sql, expression.value) : quoted(name);
    };
    const within = (subject: Statement.Fragment, entry: Column, values: readonly (string | number)[]) => sql`${subject} IN (${sql.literal(values.map((value) => formatConstant(entry, value)).join(', '))})`;
    const predicate = ({ column: name, negated, values }: Table['indexes'][number]['where'][number]): Statement.Fragment => {
        const entry = Record.get(byName, name);
        if (Option.isNone(values) || Option.isNone(entry)) {
            return spaced([resolveOperand(name), negated ? 'IS NOT NULL' : 'IS NULL']);
        }
        const membership = within(resolveOperand(name), entry.value, values.value);
        return negated ? sql`(${membership}) IS NOT TRUE` : membership;
    };
    const formatIndexKey = ({ column: name, casefold }: Table['indexes'][number]['keys'][number], method: Table['indexes'][number]['method']) => {
        const opclass = Option.flatMap(Record.get(byName, name), ({ kind }) => engine.opclass?.(method, kind) ?? Option.none());
        return {
            text: spaced([casefold ? engine.casefold(sql, name) : resolveOperand(name), ...(Option.isSome(opclass) ? [opclass.value.name] : [])]),
            extensions: Option.isSome(opclass) ? opclass.value.extensions : [],
        };
    };
    const buildCheck = (entry: Column, subject: Statement.Fragment): Option.Option<{ readonly condition: Statement.Fragment; readonly text: Statement.Fragment }> => {
        if (Option.isSome(entry.generated)) {
            return Option.none();
        }
        const formatBound = Column.Bound.$match({
            Compare: ({ op, value, subject: measured }) => {
                const subjectSql = measured === 'codePoints' ? engine.codePoints(sql, subject) : subject;
                if (typeof value === 'number') {
                    return spaced([subjectSql, op, `${value}`]);
                }
                const limit = value instanceof Date ? Reconciliation.literal(value.toISOString()) : formatConstant(entry, value.toString());
                return spaced([subjectSql, op, limit]);
            },
            MultipleOf: ({ divisor }) => spaced([subject, '%', `${divisor}`, '= 0']),
            Cased: ({ case: casing }) => engine.cased(sql, subject, casing),
        });
        const clauses = [
            ...(Array.isReadonlyArrayNonEmpty(entry.literals) ? [within(subject, entry, entry.literals)] : []),
            ...(entry.kind === 'integer' && !entry.textual ? [sql`${subject} BETWEEN ${sql.literal((-Number.MAX_SAFE_INTEGER).toString())} AND ${sql.literal(Number.MAX_SAFE_INTEGER.toString())}`] : []),
            ...entry.bounds.map(formatBound),
            ...engine.domain(sql, subject, entry.kind),
        ];
        if (Array.isReadonlyArrayEmpty(clauses)) {
            return Option.none();
        }
        const condition = conjunction(clauses);
        return Option.some({ condition, text: sql`CHECK (${condition})` });
    };
    const formatConstraint = engine.constraint;
    const drafts = entries.map((entry) => {
        const type = engine.type(entry);
        const defaultSql = Option.map(entry.default, (value) => formatConstant(entry, value));
        const name = quoted(entry.name);
        const generatedExpression = formatGenerated(entry);
        const checkName = label([entry.name, 'check']);
        const check = buildCheck(entry, name);
        const subjectCheck = buildCheck(entry, sql.literal('subject'));
        const parts = [type, ...(Option.isSome(generatedExpression) ? [engine.generatedClause(sql, generatedExpression.value)] : []), ...(entry.nullable ? [] : ['NOT NULL']), ...(Option.isSome(defaultSql) ? [`DEFAULT ${defaultSql.value}`] : [])];
        const identity: Identity = { origin: Option.getOrNull(entry.renamedFrom) ?? entry.name, generation: entry.generation };
        const [digestInput] = sql`${spaced([...parts, ...(Option.isSome(subjectCheck) ? [subjectCheck.value.text] : [])])}`.compile(true);
        const constrained = formatConstraint !== undefined && Option.isSome(check) ? [formatConstraint(sql, checkName.name, check.value.text)] : [];
        return { entry, name, type, check: Option.map(check, Struct.assign(checkName)), defaultSql, identity, parts, constrained, digestInput };
    });
    const buildLinks = (target: (name: string) => Statement.Fragment): readonly TableLink[] =>
        references.map(({ columns, target: parent, key: parentKey, onDelete }) => ({ ...label([...columns, 'fkey']), columns, target: parent, onDelete, text: spaced(['FOREIGN KEY', sql`(${list(columns)})`, 'REFERENCES', target(parent), sql`(${list(parentKey)})`, `ON DELETE ${onDelete}`]) }));
    const builtIndexes: readonly TableIndex[] = indexes
        .filter(({ method }) => engine.methods.includes(method))
        .map((index) => {
            const { keys, unique, include, where, method, parts } = index;
            const { name } = label(parts);
            const covering = engine.covering?.(sql, unique, include) ?? { keys: [], clause: [] };
            const columns = keys.map((part) => formatIndexKey(part, method));
            const keyList = sql.csv([...columns.map(Struct.get('text')), ...covering.keys]);
            const filterClause = Array.isReadonlyArrayNonEmpty(where) ? [sql`WHERE ${conjunction(where.map(predicate))}`] : [];
            const text = (modifiers: readonly string[], on: Statement.Fragment = table) => sql`${spaced(['CREATE', ...(unique ? ['UNIQUE'] : []), 'INDEX', ...modifiers, quoted(name), 'ON', on, ...(method === 'btree' ? [] : ['USING', method]), sql`(${keyList})`, ...covering.clause, ...filterClause])}`;
            return { name, parts, extensions: Array.dedupe(columns.flatMap(Struct.get('extensions'))), configuration: Option.none(), text, declared: Option.some(index) };
        });
    const searched = Option.flatMap(search, (searchable) => Option.fromUndefinedOr(engine.fulltext?.(sql, owner, searchable)));
    const searchIndexes: readonly TableIndex[] = Option.isSome(searched) ? searched.value.indexes.map((index) => ({ ...index, declared: Option.none<Table['indexes'][number]>() })) : [];
    const identity: Identity = { origin: Option.getOrNull(declared.renamedFrom) ?? owner, generation: Array.countBy(catalog.retired, Equal.equals(owner)) };
    const links = buildLinks(quoted);
    const allIndexes = [...builtIndexes, ...searchIndexes];
    const virtual = Option.flatMap(searched, Struct.get('virtual'));
    const policy = Option.flatMap(tenant, ({ column, setting }) => Option.fromUndefinedOr(engine.policy?.(sql, owner, column.name, engine.type(column), setting)));
    const formatColumn = (name: Statement.Fragment, parts: readonly (string | Statement.Fragment)[], constrained: readonly Statement.Fragment[], marked: ReturnType<DdlEngine['comment']>) => spaced([sql`${name}${marked.inline ?? sql.literal('')}`, ...parts, ...constrained, ...(marked.trailing ?? [])]);
    return Effect.map(
        Effect.forEach(
            drafts,
            ({ entry, name, type, check, defaultSql, identity: columnIdentity, parts, constrained, digestInput }) =>
                Effect.map(hash(digestInput), (hashed): ColumnDefinition => {
                    const comment = engine.comment(sql, entry.name, { ...columnIdentity, digest: hashed });
                    return {
                        column: entry,
                        type,
                        check,
                        defaultSql,
                        identity: columnIdentity,
                        digest: hashed,
                        comment,
                        written: (held) => formatColumn(name, parts, constrained, engine.comment(sql, entry.name, { ...held, digest: hashed })),
                        text: formatColumn(name, parts, constrained, comment),
                    };
                }),
            { concurrency: 'unbounded' },
        ),
        (definitions) => ({
            declared,
            ddl: {
                table,
                staging,
                identity,
                definitions,
                links,
                indexes: allIndexes,
                virtual,
                policy,
                comments: [...(engine.comment(sql, owner, identity).statements?.(table, Option.none()) ?? []), ...definitions.flatMap(({ column, comment }) => comment.statements?.(table, Option.some(column.name)) ?? [])],
                create: ({ target = quoted, elements = [], autoincrement = false, inline = Function.constTrue, claimed = { identity, fields: [] } } = {}) => {
                    const stamps = new Map(claimed.fields.map((field) => [field.definition.column.name, field.identity]));
                    const columns = definitions.map((definition) => definition.written(stamps.get(definition.column.name) ?? definition.identity));
                    const primary = sql`PRIMARY KEY (${list(key)}${autoincrement ? sql.literal(' AUTOINCREMENT') : sql.literal('')})`;
                    const constraints =
                        formatConstraint === undefined
                            ? []
                            : buildLinks(target)
                                  .filter(inline)
                                  .map(({ name, text }) => formatConstraint(sql, name, text));
                    const marked = engine.comment(sql, owner, claimed.identity);
                    return sql`${spaced([sql`CREATE TABLE ${target(owner)}${marked.inline ?? sql.literal('')} (${sql.csv([...columns, ...elements, primary, ...constraints])})${engine.suffix?.(sql, declared) ?? sql.literal('')}`, ...(marked.trailing ?? [])])}`;
                },
            },
        }),
    );
};

// --- [DIFF]

const claimItems = <R extends LiveColumn, D extends { readonly name: string; readonly renamedFrom: Option.Option<string>; readonly identity: Identity }>(live: readonly R[], retired: readonly string[], declared: readonly D[]) => {
    const generations = Map.groupBy(retired, Function.identity);
    const [standing, retiring] = Array.partition(live, (row) => {
        const { origin, generation } = Option.getOrElse(row.identity, () => ({ origin: row.name, generation: 0 }));
        return generation < (generations.get(row.name)?.length ?? 0) ? Result.fail(row) : Result.succeed({ row, origin, generation, recorded: row.identity });
    });
    const take = (claimed: HashSet.HashSet<string>, matches: (candidate: (typeof standing)[number]) => boolean) => {
        const pick = Array.findFirst(standing, (candidate) => !HashSet.has(claimed, candidate.row.name) && matches(candidate));
        return [Option.match(pick, { onNone: () => claimed, onSome: (candidate) => HashSet.add(claimed, candidate.row.name) }), pick] as const;
    };
    const [owners, owned] = Array.mapAccum(declared, HashSet.empty<string>(), (claimed, item) => {
        const aliases = new Set([item.name, ...Option.toArray(item.renamedFrom)]);
        return take(claimed, (candidate) => candidate.generation === item.identity.generation && (aliases.has(candidate.row.name) || aliases.has(candidate.origin)));
    });
    const paired = Array.zip(declared, owned);
    const [, chosen] = Array.mapAccum(paired, owners, (claimed, [item, own]) => (Option.isSome(own) ? ([claimed, own] as const) : take(claimed, (candidate) => candidate.row.name === item.name)));
    const found = Array.zipWith(paired, chosen, ([item, own], choice) => ({
        item,
        row: Option.map(choice, Struct.get('row')),
        owned: Option.isSome(own),
        identity: Option.isSome(choice) ? { origin: choice.value.origin, generation: choice.value.generation } : { origin: item.identity.origin, generation: item.identity.generation },
        recorded: Option.flatMap(choice, Struct.get('recorded')),
    }));
    const renamed = Array.filterMap(
        found,
        Filter.fromPredicateOption(({ item, row }) => Option.filter(row, ({ name }) => name !== item.name).pipe(Option.map((current) => ({ row: current, item })))),
    );
    return { found, retiring, renamed, claimed: Array.getSomes(found.map(Struct.get('row'))) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reconciliation };
