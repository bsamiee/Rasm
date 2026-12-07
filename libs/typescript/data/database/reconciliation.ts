import { Array, Boolean, type Cause, Context, Duration, Effect, Equal, Filter, Function, Graph, HashSet, Layer, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { SqlClient, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import { Column } from '#/column';
import type { Engine } from '#/engine';
import { ReconciliationError } from '#/error';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

interface ObservedColumn {
    readonly name: string;
    readonly identity: Option.Option<Identity>;
}
interface ObservedTable extends ObservedColumn {
    readonly columns: readonly ObservedColumn[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string }[];
}
type DdlEngine = Omit<Engine['Service'], 'names' | 'plan'>;
type TableIndex = ReturnType<NonNullable<DdlEngine['fulltext']>>['indexes'][number] & { readonly declared: Option.Option<Table['indexes'][number]> };
type CompiledTable = Effect.Success<ReturnType<typeof compileTable>>;
type ColumnDefinition = CompiledTable['ddl']['definitions'][number];
interface MatchedTable<L extends ObservedTable> {
    readonly declared: Table;
    readonly ddl: CompiledTable['ddl'];
    readonly live: L;
    readonly owned: boolean;
    readonly identity: Identity;
    readonly recorded: Option.Option<Identity>;
    readonly fields: readonly {
        readonly definition: ColumnDefinition;
        readonly found: Option.Option<L['columns'][number]>;
        readonly owned: boolean;
        readonly identity: Identity;
        readonly recorded: Option.Option<Identity>;
        readonly metadata: Identity;
        readonly recordedDigest: Option.Option<string>;
    }[];
    readonly dropping: readonly L['columns'][number][];
    readonly retained: readonly L['columns'][number][];
    readonly renames: readonly { readonly from: string; readonly to: string }[];
    readonly renamed: (name: string) => string;
    readonly added: readonly ColumnDefinition[];
    readonly required: readonly ColumnDefinition[];
    readonly previousIdentifier: (parts: readonly string[]) => string;
    readonly retiredIndexes: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const identifier = { maxBytes: 63, radix: 36, base: 257, modulus: 2_147_483_647 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const digestService = Layer.build(Digest.layerWebCrypto).pipe(Effect.scoped, Effect.map(Context.get(Digest.Digest)));

class Identity extends Schema.Opaque<Identity>()(Schema.Struct({ origin: Schema.String, generation: Schema.Int, digest: Schema.optionalKey(Schema.String.pipe(Schema.catchDecoding(() => Effect.succeedNone))) })) {
    static readonly json = Schema.fromJsonString(Identity);
    static readonly decode = Schema.decodeOption(Identity.json);
}
class Reconciliation<L extends ObservedTable = ObservedTable> {
    // --- [CONSTRUCTORS]

    static readonly #withDigest = <A>(run: (hash: (text: string) => Effect.Effect<string>) => Effect.Effect<A>): Effect.Effect<A> => Effect.flatMap(digestService, (service) => run((text) => service.digestHex(Digest.sha256, encoder.encode(text))));
    static readonly #isPopulated = SqlSchema.findOne({
        Request: Schema.String,
        Result: Schema.Struct({ populated: Schema.BooleanFromBit }),
        execute: (name) => SqlClient.SqlClient.use((sql) => sql`SELECT EXISTS (SELECT 1 FROM ${sql(name)}) AS populated`),
    });
    static readonly Identity = Identity;
    static readonly literal = (text: string) => `'${text.replaceAll("'", "''")}'`;
    static readonly identifier = (parts: readonly string[]) => {
        const name = parts.join('_');
        const encoded = encoder.encode(name);
        return Boolean.match(encoded.length <= identifier.maxBytes, {
            onTrue: () => name,
            onFalse: () => {
                const suffix = `_${encoded.reduce((hash, byte) => (hash * identifier.base + byte) % identifier.modulus, 0).toString(identifier.radix)}`;
                return `${name.slice(0, encoder.encodeInto(name, new Uint8Array(identifier.maxBytes - suffix.length)).read)}${suffix}`;
            },
        });
    };
    static readonly digest = (text: string): Effect.Effect<string> => Reconciliation.#withDigest((hash) => hash(text));
    static readonly digestAll = <A>(items: readonly A[], serialize: (item: A) => string): Effect.Effect<readonly string[]> => Reconciliation.#withDigest((hash) => Effect.forEach(items, Function.flow(serialize, hash), { concurrency: 'unbounded' }));
    static readonly validate = (engine: Pick<Engine['Service'], 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, catalog: Catalog) =>
        ReconciliationError.raise([...duplicateGroups(catalog.tables, Struct.get('name')).flatMap(([name, group]) => ReconciliationError.unsupported(name, 'duplicateTable', group.flatMap(Struct.get('key')))), ...catalog.tables.flatMap((table) => validateTable(engine, table))]);
    static readonly ddl = (sql: SqlClient.SqlClient, engine: DdlEngine, catalog: Catalog): Effect.Effect<readonly CompiledTable[]> => Reconciliation.#withDigest((hash) => Effect.forEach(catalog.tables, (declared) => compileTable(sql, engine, catalog, declared, hash), { concurrency: 'unbounded' }));
    static readonly diff = <T extends ObservedTable>(sql: SqlClient.SqlClient, engine: Pick<Engine['Service'], 'rename'>, catalog: Catalog, ddl: readonly CompiledTable[], observed: readonly T[]): Reconciliation<T> => new Reconciliation(sql, engine, catalog, ddl, observed);

    // --- [INSTANCE]

    readonly created: ReturnType<typeof orderCreated>;
    readonly matched: readonly MatchedTable<L>[];
    readonly removed: readonly string[];
    readonly populated: Effect.Effect<readonly string[], SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly #sql: SqlClient.SqlClient;
    readonly #engine: Pick<Engine['Service'], 'rename'>;
    readonly #undeclaredTables: readonly L[];
    readonly #byLiveName: ReadonlyMap<string, MatchedTable<L>>;

    private constructor(sql: SqlClient.SqlClient, engine: Pick<Engine['Service'], 'rename'>, catalog: Catalog, ddl: readonly CompiledTable[], observed: readonly L[]) {
        this.#sql = sql;
        this.#engine = engine;
        const located = matchLive(
            observed,
            catalog.retired,
            ddl.map((table) => ({ table, name: table.declared.name, renamedFrom: table.declared.renamedFrom, identity: table.ddl.identity })),
        );
        const [matchedFound, createdFound] = Array.partition(located.found, (entry) => Option.match(entry.row, { onNone: () => Result.fail(entry.item.table), onSome: (live) => Result.succeed({ ...entry, live }) }));
        const matched = matchedFound.map(diffTable);
        const removed = located.retiring.map(Struct.get('name'));
        const accountedTables = new Set(Iterator.concat(removed, located.matched.map(Struct.get('name'))));
        this.created = orderCreated(createdFound);
        this.matched = matched;
        this.removed = removed;
        this.#undeclaredTables = observed.filter(({ name }) => !accountedTables.has(name));
        this.populated = Effect.filter(
            matched.filter(({ required }) => Array.isReadonlyArrayNonEmpty(required)).map(({ live }) => live.name),
            (name) => Effect.map(Reconciliation.#isPopulated(name), Struct.get('populated')),
        ).pipe(Effect.provideService(SqlClient.SqlClient, sql));
        this.#byLiveName = new Map(matched.map((entry) => [entry.live.name, entry]));
    }

    resolveTarget(live: string): { readonly name: string; readonly renamed: (name: string) => string } {
        return UndefinedOr.match(this.#byLiveName.get(live), { onUndefined: () => ({ name: live, renamed: Function.identity<string> }), onDefined: ({ declared, renamed }) => ({ name: declared.name, renamed }) });
    }

    plan(
        parts: Record.ReadonlyRecord<'preamble' | 'opening' | 'statements' | 'concurrent', readonly Statement.Statement<object>[]> & {
            readonly concurrently: Effect.Effect<void, SqlError.SqlError>;
            readonly findings: readonly ReconciliationError['findings'][number][];
            readonly replaced: readonly string[];
            readonly populated: readonly string[];
            readonly undeclared: {
                readonly indexes: readonly string[];
                readonly references: readonly { readonly table: string; readonly columns: readonly string[]; readonly target: string }[];
            };
            readonly drifted: (entry: MatchedTable<L>, field: MatchedTable<L>['fields'][number]) => boolean;
        },
    ) {
        const replacedSet = new Set(parts.replaced);
        const populatedSet = new Set(parts.populated);
        const removedSet = new Set(this.removed);
        const dropped = removedSet.union(replacedSet);
        const findings = [
            ...this.matched
                .filter(({ live }) => populatedSet.has(live.name))
                .flatMap(({ declared, required }) =>
                    ReconciliationError.required(
                        declared.name,
                        required.map(({ column }) => column.name),
                    ),
                ),
            ...this.matched.filter(Struct.get('owned')).flatMap((entry) =>
                ReconciliationError.retype(
                    entry.declared.name,
                    entry.fields.filter((field) => field.owned && !field.definition.column.retype && parts.drifted(entry, field)).map(({ definition }) => definition.column.name),
                ),
            ),
            ...this.#undeclaredTables.flatMap(({ name, references }) => references.filter(({ target }) => dropped.has(target)).flatMap(({ columns: linked, target }) => ReconciliationError.retainedReference(name, linked, target))),
            ...(removedSet.size === 0
                ? []
                : this.matched.flatMap((entry) => {
                      const declaredLinks = HashSet.fromIterable(entry.ddl.foreignKeys.map(Struct.get('columns')));
                      const droppingNames = new Set(entry.dropping.map(Struct.get('name')));
                      return entry.live.references.flatMap(({ columns, target }) =>
                          Boolean.match(removedSet.has(target) && droppingNames.isDisjointFrom(new Set(columns)), {
                              onFalse: Array.empty<ReconciliationError['findings'][number]>,
                              onTrue: () => {
                                  const linked = Array.map(columns, entry.renamed);
                                  return HashSet.has(declaredLinks, linked) ? [] : ReconciliationError.retainedReference(entry.declared.name, linked, target);
                              },
                          }),
                      );
                  })),
            ...parts.findings,
        ];
        const planned = {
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
            undeclared: {
                tables: this.#undeclaredTables.map(Struct.get('name')),
                columns: this.matched.flatMap(({ declared, retained }) => retained.map(({ name }) => ({ table: declared.name, column: name }))),
                ...parts.undeclared,
            },
        };
        return Effect.as(ReconciliationError.raise(findings), planned);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALIDATION]

const duplicateGroups = <A, K>(items: readonly A[], key: (item: A) => K) =>
    Map.groupBy(items, key)
        .entries()
        .filter(([, group]) => group.length > 1);
const validateTable = (engine: Pick<Engine['Service'], 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, table: Table) => {
    const { name: tableName, key, references, columns, indexes, tenant, search, mergeTree } = table;
    const all = Record.values(columns);
    const linked = new Set(Iterator.concat(key, references.flatMap(Struct.get('columns'))));
    const generatedConditions = all.flatMap(({ generated }) => generated.pipe(Option.filter(Column.Generated.$is('Where')), Option.toArray).flatMap(Struct.get('where')));
    const conditionsByColumn = Map.groupBy([...indexes.flatMap(Struct.get('where')), ...generatedConditions], Struct.get('column'));
    const duplicateNames = duplicateGroups(all, Struct.get('name')).map(([name]) => name);
    const renamedColumns = Array.filterMap(all, ({ name, renamedFrom }) => Option.match(renamedFrom, { onNone: () => Result.failVoid, onSome: (alias) => Result.succeed({ alias, name }) }));
    const duplicateAliases = duplicateGroups(renamedColumns, Struct.get('alias')).flatMap(([, group]) => group.map(Struct.get('name')));
    const invalidColumns = all
        .filter((entry) => {
            const values = [...Option.toArray(entry.default), ...(conditionsByColumn.get(entry.name) ?? []).flatMap(({ values: allowed }) => Option.getOrElse(allowed, Array.empty))];
            return entry.refusals.includes('invalid') || (Array.isReadonlyArrayNonEmpty(values) && values.some((value) => Option.isNone(Schema.decodeOption(entry.schema)(value))));
        })
        .map(Struct.get('name'));
    return [
        ...ReconciliationError.unsupported(tableName, 'duplicateColumn', [...duplicateNames, ...duplicateAliases]),
        ...ReconciliationError.unsupported(
            tableName,
            'duplicateIndex',
            duplicateGroups(indexes, ({ parts }) => Reconciliation.identifier([tableName, ...parts]))
                .flatMap(([, group]) => group.flatMap(Struct.get('keys')))
                .map(Struct.get('column'))
                .toArray(),
        ),
        ...ReconciliationError.unsupported(tableName, 'referenceArity', references.filter(({ columns: cols, key: targetKey }) => cols.length !== targetKey.length).flatMap(Struct.get('columns'))),
        ...ReconciliationError.unsupported(tableName, 'unbounded', all.filter(({ refusals }) => refusals.includes('unbounded')).map(Struct.get('name'))),
        ...ReconciliationError.unsupported(tableName, 'mixed', all.filter(({ refusals }) => refusals.includes('mixed')).map(Struct.get('name'))),
        ...ReconciliationError.unsupported(tableName, 'generatedKey', all.filter(({ name, generated }) => Option.isSome(generated) && linked.has(name)).map(Struct.get('name'))),
        ...ReconciliationError.unsupported(tableName, 'invalid', invalidColumns),
        ...(engine.policy === undefined
            ? ReconciliationError.unsupported(
                  tableName,
                  'tenant',
                  Option.toArray(tenant).map(({ column }) => column.name),
              )
            : []),
        ...(engine.fulltext === undefined ? ReconciliationError.unsupported(tableName, 'fulltext', Option.match(search, { onNone: Array.empty<string>, onSome: ({ columns: searched }) => searched.map(Struct.get('name')) })) : []),
        ...(engine.mergeTree === true
            ? ReconciliationError.unsupported(tableName, 'mergeTreeExpires', Option.filter(mergeTree.expires, ({ after }) => !Duration.isFinite(after) || !Duration.isGreaterThan(after, Duration.zero)).pipe(Option.map(Struct.get('column')), Option.toArray))
            : ReconciliationError.unsupported(tableName, 'mergeTree', [...Option.toArray(mergeTree.expires).map(Struct.get('column')), ...Option.toArray(mergeTree.version), ...Record.keys(mergeTree.codecs)])),
        ...engine.refusals(table),
    ];
};

// --- [DDL]

const compileTable = (sql: SqlClient.SqlClient, engine: DdlEngine, catalog: Catalog, declared: Table, hash: (text: string) => Effect.Effect<string>) => {
    const { name: tableName, search, tenant, indexes } = declared;
    const entries = Record.values(declared.columns);
    const quoted = (name: string): Statement.Fragment => sql`${sql(name)}`;
    const table = quoted(tableName);
    const columnsByName = new Map(entries.map((entry) => [entry.name, entry]));
    const constant: NonNullable<DdlEngine['constant']> = engine.constant ?? (({ kind }, value) => (kind === 'integer' || kind === 'real' || kind === 'boolean' ? `${value}` : Reconciliation.literal(`${value}`)));
    const formatGenerated = (entry: Column): Option.Option<Statement.Fragment> => Option.map(entry.generated, Column.Generated.$match({ Path: (spec) => engine.generatedExpression(sql, entry, spec), Where: ({ where }) => sql.join(' AND ', false)(where.map(formatPredicate)) }));
    const resolveOperand = (name: string): Statement.Fragment =>
        Option.all([Option.fromUndefinedOr(engine.indexExpression), Option.fromUndefinedOr(columnsByName.get(name))]).pipe(
            Option.flatMap(([formatIndex, entry]) =>
                entry.pipe(
                    formatGenerated,
                    Option.map((fragment) => formatIndex(sql, fragment)),
                ),
            ),
            Option.getOrElse(() => quoted(name)),
        );
    const formatPredicate = ({ column: name, negated, values }: Table['indexes'][number]['where'][number]): Statement.Fragment => {
        const operand = resolveOperand(name);
        return Option.match(values, {
            onNone: () => sql.join(' ', false)([operand, negated ? 'IS NOT NULL' : 'IS NULL']),
            onSome: (allowed) => {
                const formatValue = UndefinedOr.match(columnsByName.get(name), { onUndefined: () => (value: string | number) => (Predicate.isNumber(value) ? `${value}` : Reconciliation.literal(value)), onDefined: (column) => (value: string | number) => constant(column, value) });
                const membership = sql`${operand} IN (${sql.literal(allowed.map(formatValue).join(', '))})`;
                return negated ? sql`(${membership}) IS NOT TRUE` : membership;
            },
        });
    };
    const buildCheck = (entry: Column, subject: Statement.Fragment) =>
        Boolean.match(Option.isSome(entry.generated), {
            onTrue: Option.none,
            onFalse: () => {
                const clauses = [
                    ...(Array.isReadonlyArrayNonEmpty(entry.literals) ? [sql`${subject} IN (${sql.literal(entry.literals.map((value) => constant(entry, value)).join(', '))})`] : []),
                    ...(entry.kind === 'integer' && !entry.stringEncoded ? [sql`${subject} BETWEEN ${sql.literal(`${-Number.MAX_SAFE_INTEGER} AND ${Number.MAX_SAFE_INTEGER}`)}`] : []),
                    ...entry.bounds.map(
                        Column.Bound.$match({
                            Compare: ({ op, value, subject: measured }) => {
                                const target = measured === 'codePoints' ? engine.codePoints(sql, subject) : subject;
                                return Predicate.isNumber(value) ? sql.join(' ', false)([target, op, `${value}`]) : sql.join(' ', false)([target, op, constant(entry, value instanceof Date ? value.toISOString() : value.toString())]);
                            },
                            MultipleOf: ({ divisor }) => sql.join(' ', false)([subject, '%', `${divisor}`, '= 0']),
                            Cased: ({ case: casing }) => engine.cased(sql, subject, casing),
                        }),
                    ),
                    ...engine.domain(sql, subject, entry.kind),
                ];
                return Array.match(clauses, {
                    onEmpty: Option.none,
                    onNonEmpty: (nonEmpty) => {
                        const condition = sql.join(' AND ', false)(nonEmpty);
                        return Option.some({ condition, text: sql`CHECK (${condition})` });
                    },
                });
            },
        });
    const foreignKeysFor = (target: (name: string) => Statement.Fragment) =>
        declared.references.map(({ columns, target: parent, key: parentKey, onDelete }) => {
            const parts = [...columns, 'fkey'];
            return { name: Reconciliation.identifier([tableName, ...parts]), parts, columns, target: parent, onDelete, text: sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(columns.map(quoted))})`, 'REFERENCES', target(parent), sql`(${sql.csv(parentKey.map(quoted))})`, `ON DELETE ${onDelete}`]) };
        });
    const compileColumn = (entry: Column) => {
        const type = engine.type(entry);
        const defaultSql = Option.map(entry.default, (value) => constant(entry, value));
        const name = quoted(entry.name);
        const checkParts = [entry.name, 'check'];
        const checkName = { name: Reconciliation.identifier([tableName, ...checkParts]), parts: checkParts };
        const check = buildCheck(entry, name);
        const parts = [type, ...entry.pipe(formatGenerated, Option.toArray).map((expression) => engine.generatedClause(sql, expression)), ...(entry.nullable ? [] : ['NOT NULL']), ...Option.toArray(defaultSql).map((value) => `DEFAULT ${value}`)];
        const identity: Identity = { origin: Option.getOrElse(entry.renamedFrom, () => entry.name), generation: entry.generation };
        const [digestInput] = sql`${sql.join(' ', false)([...parts, ...Option.toArray(buildCheck(entry, sql.literal('subject'))).map(Struct.get('text'))])}`.compile(true);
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
    const builtIndexes: readonly TableIndex[] = indexes
        .filter(({ method }) => engine.methods.includes(method))
        .map((index): TableIndex => {
            const { keys, unique, include, where, method, parts } = index;
            const name = Reconciliation.identifier([tableName, ...parts]);
            const covering = engine.covering?.(sql, unique, include) ?? { keys: [], clause: [] };
            const columns = keys.map(({ column, casefold }) => {
                const entry = columnsByName.get(column);
                const opclass = (entry === undefined ? undefined : engine.opclass?.(method, entry.kind)) ?? Option.none();
                return {
                    text: sql.join(' ', false)([casefold ? engine.casefold(sql, column) : resolveOperand(column), ...Option.toArray(opclass).map(Struct.get('name'))]),
                    extensions: Option.toArray(opclass).flatMap(Struct.get('extensions')),
                };
            });
            const keyList = sql.csv([...columns.map(Struct.get('text')), ...covering.keys]);
            const filterClause = Array.isReadonlyArrayNonEmpty(where) ? [sql`WHERE ${sql.join(' AND ', false)(where.map(formatPredicate))}`] : [];
            const text = (modifiers: readonly string[], target?: (name: string) => Statement.Fragment) =>
                sql`${sql.join(' ', false)(['CREATE', ...(unique ? ['UNIQUE'] : []), 'INDEX', ...modifiers, quoted(name), 'ON', target === undefined ? table : target(tableName), ...(method === 'btree' ? [] : ['USING', method]), sql`(${keyList})`, ...covering.clause, ...filterClause])}`;
            return { name, parts, extensions: Array.dedupe(columns.flatMap(Struct.get('extensions'))), configuration: Option.none(), text, declared: Option.some(index) };
        });
    const searched = Option.flatMapNullishOr(search, (searchable) => engine.fulltext?.(sql, tableName, searchable));
    const searchIndexes: readonly TableIndex[] = Option.match(searched, { onNone: Array.empty, onSome: ({ indexes: fulltextIndexes }) => fulltextIndexes.map((index) => ({ ...index, declared: Option.none() })) });
    const identity: Identity = { origin: Option.getOrElse(declared.renamedFrom, () => tableName), generation: Array.countBy(catalog.retired, Equal.equals(tableName)) };
    const foreignKeys = foreignKeysFor(quoted);
    const policy = Option.flatMapNullishOr(tenant, ({ column, setting }) => engine.policy?.(sql, tableName, column.name, engine.type(column), setting));
    return Effect.map(Effect.forEach(entries, compileColumn, { concurrency: 'unbounded' }), (definitions) => ({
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
            create: ({
                target = quoted,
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
            } = {}) => {
                const stamps = new Map(claimed.fields.map((field) => [field.definition.column.name, field.identity]));
                const columns = definitions.map((definition) => definition.written(stamps.get(definition.column.name) ?? definition.identity));
                const primary = sql`PRIMARY KEY (${sql.csv(declared.key.map(quoted))}${sql.literal(autoincrement ? ' AUTOINCREMENT' : '')})`;
                const formatConstraint = engine.constraint;
                const constraints =
                    formatConstraint === undefined
                        ? []
                        : foreignKeysFor(target)
                              .filter(inline)
                              .map(({ name, text }) => formatConstraint(sql, name, text));
                const marked = engine.comment(sql, tableName, claimed.identity);
                return sql`${sql.join(' ', false)([sql`CREATE TABLE ${target(tableName)}${marked.inline ?? sql.literal('')} (${sql.csv([...columns, ...elements, primary, ...constraints])})${engine.suffix?.(sql, declared) ?? sql.literal('')}`, ...(marked.trailing ?? [])])}`;
            },
        },
    }));
};

// --- [DIFF]

const matchLive = <R extends ObservedColumn, D extends { readonly name: string; readonly renamedFrom: Option.Option<string>; readonly identity: Identity }>(live: readonly R[], retired: readonly string[], declared: readonly D[]) => {
    const generations = Map.groupBy(retired, Function.identity);
    const [active, retiring] = Array.partition(live, (row) => {
        const { origin, generation } = Option.getOrElse(row.identity, () => ({ origin: row.name, generation: 0 }));
        return generation < (generations.get(row.name)?.length ?? 0) ? Result.fail(row) : Result.succeed({ row, origin, generation });
    });
    type Candidate = (typeof active)[number];
    const passes: readonly { readonly markOwned: boolean; readonly matches: (item: D, candidate: Candidate) => boolean }[] = [
        { markOwned: true, matches: (item, candidate) => candidate.generation === item.identity.generation && candidate.row.name === item.name },
        { markOwned: true, matches: (item, candidate) => candidate.generation === item.identity.generation && (Option.contains(item.renamedFrom, candidate.row.name) || candidate.origin === item.name || Option.contains(item.renamedFrom, candidate.origin)) },
        { markOwned: false, matches: (item, candidate) => candidate.row.name === item.name },
    ];
    const initial: readonly [HashSet.HashSet<string>, readonly { readonly item: D; readonly choice: Option.Option<Candidate>; readonly owned: boolean }[]] = [HashSet.empty(), declared.map((item) => ({ item, choice: Option.none(), owned: false }))];
    const [, resolved] = passes.reduce(
        ([claimed, items], { markOwned, matches }) =>
            Array.mapAccum(items, claimed, (used, entry) =>
                Option.match(entry.choice, {
                    onSome: () => [used, entry] as const,
                    onNone: () => {
                        const pick = Array.findFirst(active, (candidate) => !HashSet.has(used, candidate.row.name) && matches(entry.item, candidate));
                        return Option.match(pick, {
                            onNone: () => [used, entry] as const,
                            onSome: ({ row }) => [HashSet.add(used, row.name), { ...entry, choice: pick, owned: markOwned }] as const,
                        });
                    },
                }),
            ),
        initial,
    );
    const found = resolved.map(({ item, choice, owned }) => ({
        item,
        row: Option.map(choice, Struct.get('row')),
        owned,
        identity: Option.match(choice, { onNone: () => item.identity, onSome: ({ origin, generation }): Identity => ({ origin, generation }) }),
        recorded: Option.flatMap(choice, ({ row }) => row.identity),
    }));
    return { found, retiring, matched: Array.filterMap(found, Filter.fromPredicateOption(Struct.get('row'))) };
};
const diffTable = <L extends ObservedTable>({ item: { table }, live, owned, identity, recorded }: { readonly item: { readonly table: CompiledTable }; readonly live: L; readonly owned: boolean; readonly identity: Identity; readonly recorded: Option.Option<Identity> }): MatchedTable<L> => {
    const matchedColumns = matchLive(
        live.columns,
        table.declared.retired.columns,
        table.ddl.definitions.map((definition) => ({ definition, name: definition.column.name, renamedFrom: definition.column.renamedFrom, identity: definition.identity })),
    );
    const fields = matchedColumns.found.map(({ item: { definition }, row: found, owned: fieldOwned, identity: fieldIdentity, recorded: fieldRecorded }) => ({
        definition,
        found,
        owned: fieldOwned,
        identity: fieldIdentity,
        recorded: fieldRecorded,
        metadata: { ...fieldIdentity, digest: definition.digest },
        recordedDigest: Option.flatMapNullishOr(fieldRecorded, Struct.get('digest')),
    }));
    const renames = Array.filterMap(fields, ({ definition, found }) =>
        Option.match(found, {
            onNone: () => Result.failVoid,
            onSome: ({ name }) => (name === definition.column.name ? Result.failVoid : Result.succeed({ from: name, to: definition.column.name })),
        }),
    );
    const renamed = new Map(renames.map(({ from, to }) => [from, to]));
    const original = new Map(renames.map(({ from, to }) => [to, from]));
    const dropping = owned ? matchedColumns.retiring : [];
    const accounted = new Set(Iterator.concat(dropping.map(Struct.get('name')), matchedColumns.matched.map(Struct.get('name'))));
    const missing = Array.filterMap(fields, ({ definition, found }) => (Option.isNone(found) ? Result.succeed(definition) : Result.failVoid));
    const added = Array.sortWith(missing, ({ column }) => Option.exists(column.generated, Column.Generated.$is('Where')), Order.Boolean);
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
        added,
        required: added.filter(({ column }) => !column.nullable && Option.isNone(column.default) && Option.isNone(column.generated)),
        previousIdentifier: (parts) => Reconciliation.identifier([live.name, ...parts.map((name) => original.get(name) ?? name)]),
        retiredIndexes: table.declared.retired.indexes.map((parts) => Reconciliation.identifier([live.name, ...parts])),
    };
};
const orderCreated = (unordered: readonly CompiledTable[]) => {
    const positions = new Map(unordered.map(({ declared }, index) => [declared.name, index]));
    const nodes = unordered.map((data, index) => ({ index, data }));
    const edges = unordered
        .flatMap((entry, target) =>
            Array.filterMap(entry.ddl.foreignKeys, (data) => {
                const source = positions.get(data.target);
                return source === undefined || source === target ? Result.failVoid : Result.succeed({ source, target, data });
            }),
        )
        .map((edge, index) => ({ ...edge, index }));
    const graph = Graph.fromSnapshot({ type: 'directed', nodes, edges });
    const componentOf = new Map(Graph.stronglyConnectedComponents(graph).flatMap((component, group) => component.map((node) => [node, group] as const)));
    const [acyclic, cyclic] = Array.partition(edges, (edge) => (componentOf.get(edge.source) === componentOf.get(edge.target) ? Result.fail(edge) : Result.succeed(edge)));
    const deferredByChild = Map.groupBy(cyclic, Struct.get('target'));
    const dag = Array.isReadonlyArrayEmpty(cyclic) ? graph : Graph.fromSnapshot({ type: 'directed', nodes, edges: acyclic });
    const ordered = Graph.topo(dag);
    return Iterator.from(Graph.entries(ordered))
        .map(([index, entry]) => ({ ...entry, deferred: (deferredByChild.get(index) ?? []).map(Struct.get('data')) }))
        .toArray();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reconciliation };
