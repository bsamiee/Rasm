import { Array, Duration, Effect, Equal, Filter, Function, Graph, HashSet, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { SqlClient, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import { ReconciliationError } from '#/errors';
import { Column } from '#/schema/column';
import type { Table } from '#/schema/table';

// --- [TYPES] ---------------------------------------------------------------------------

interface ObservedColumn {
    readonly name: string;
    readonly identity: Option.Option<Identity>;
}
interface ObservedTable extends ObservedColumn {
    readonly columns: readonly ObservedColumn[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string }[];
}
type Dialect = {
    readonly type: (entry: Column) => string;
    readonly constant: (entry: Column, value: string | number) => string;
    readonly codePoints: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => Statement.Fragment;
    readonly cased: (sql: SqlClient.SqlClient, subject: Statement.Fragment, casing: 'lower' | 'upper') => Statement.Fragment;
    readonly domain: (sql: SqlClient.SqlClient, subject: Statement.Fragment, kind: Column['kind']) => readonly Statement.Fragment[];
    readonly generatedExpression: (sql: SqlClient.SqlClient, entry: Column, generated: ReturnType<typeof Column.Generated.Path>) => Statement.Fragment;
    readonly generatedClause: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
    readonly constraint?: (sql: SqlClient.SqlClient, name: string, text: Statement.Fragment) => Statement.Fragment;
    readonly identifier?: (parts: readonly string[]) => string;
    readonly casefold: (sql: SqlClient.SqlClient, name: string) => Statement.Fragment;
    readonly opclass?: (method: Table['indexes'][number]['method'], kind: Column['kind']) => Option.Option<{ readonly name: string; readonly extensions: readonly string[] }>;
    readonly indexExpression?: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
    readonly methods: readonly Table['indexes'][number]['method'][];
    readonly covering?: (sql: SqlClient.SqlClient, unique: boolean, include: readonly string[]) => { readonly keys: readonly Statement.Fragment[]; readonly clause: readonly Statement.Fragment[] };
    readonly suffix?: (sql: SqlClient.SqlClient, table: Catalog['tables'][number]) => Statement.Fragment;
    readonly rename: (sql: SqlClient.SqlClient, from: string, to: Statement.Fragment) => Statement.Statement<object>;
    readonly fulltext?: (
        sql: SqlClient.SqlClient,
        tableName: string,
        search: Option.Option.Value<Table['search']>,
    ) => {
        readonly indexes: readonly {
            readonly name: string;
            readonly parts: readonly string[];
            readonly extensions: readonly string[];
            readonly configuration: Option.Option<{ readonly name: string; readonly configuration: string; readonly filters: readonly string[] }>;
            readonly text: (modifiers: readonly string[], target?: (name: string) => Statement.Fragment) => Statement.Statement<object>;
        }[];
        readonly virtual: Option.Option<{ readonly name: string; readonly create: Statement.Statement<object>; readonly triggers: readonly { readonly name: string; readonly create: Statement.Statement<object> }[]; readonly rebuild: Statement.Statement<object> }>;
    };
    readonly policy?: (
        sql: SqlClient.SqlClient,
        tableName: string,
        tenant: Option.Option.Value<Table['tenant']>,
    ) => { readonly name: string; readonly parts: readonly string[]; readonly rule: Statement.Fragment; readonly text: (role: Statement.Fragment, target?: (name: string) => Statement.Fragment) => Statement.Statement<object> };
    readonly mergeTree?: true;
    readonly comment: (sql: SqlClient.SqlClient, name: string, identity: Identity) => { readonly inline?: Statement.Fragment; readonly trailing?: readonly Statement.Fragment[]; readonly statements?: (table: Statement.Fragment, column: Option.Option<string>) => readonly Statement.Statement<object>[] };
    readonly refusals: (table: Catalog['tables'][number]) => readonly ReconciliationError['findings'][number][];
};
type TableIndex = ReturnType<NonNullable<Dialect['fulltext']>>['indexes'][number] & { readonly declared: Option.Option<Table['indexes'][number]> };
type CompiledTable = Effect.Success<ReturnType<typeof Reconciliation.ddl>>['tables'][number];
type MatchedTable<L extends ObservedTable> = ReturnType<typeof diffTable<L>>;
type Identity = typeof Reconciliation.Identity.Type;

// --- [MODELS] --------------------------------------------------------------------------

class Reconciliation<L extends ObservedTable = ObservedTable> {
    // --- [CONSTRUCTORS]

    static readonly #isPopulated = SqlSchema.findOne({
        Request: Schema.String,
        Result: Schema.Struct({ populated: Schema.BooleanFromBit }),
        execute: (name) => SqlClient.SqlClient.use((sql) => sql`SELECT EXISTS (SELECT 1 FROM ${sql(name)}) AS populated`),
    });
    static readonly Identity = class Identity extends Schema.Opaque<Identity>()(Schema.Struct({ origin: Schema.String, generation: Schema.Int, digest: Schema.optionalKey(Schema.String.pipe(Schema.catchDecoding(() => Effect.succeedNone))) })) {
        static readonly decode = Schema.decodeOption(Schema.fromJsonString(Identity));
    };
    static readonly literal = (text: string) => `'${text.replaceAll("'", "''")}'`;
    static readonly digest = (text: string): Effect.Effect<string> => Digest.Digest.use((digest) => digest.digestHex(Digest.sha256, new TextEncoder().encode(text))).pipe(Effect.provide(Digest.layerWebCrypto));
    static readonly validate = (engine: Pick<Dialect, 'policy' | 'fulltext' | 'mergeTree' | 'refusals'>, catalog: Catalog) =>
        ReconciliationError.raise([
            ...Record.collect(Record.filter(Array.groupBy(catalog.tables, Struct.get('name')), Predicate.isTupleOfAtLeast(2)), (name, group) => ReconciliationError.unsupported(name, 'duplicateTable', group.flatMap(Struct.get('key')))).flat(),
            ...catalog.tables.flatMap((table) => {
                const all = Record.values(table.columns);
                const linked = new Set(Iterator.concat(table.key, table.references.flatMap(Struct.get('columns'))));
                const conditions = Array.groupBy([...table.indexes, ...all.flatMap(({ generated }) => generated.pipe(Option.filter(Column.Generated.$is('Where')), Option.toArray))].flatMap(Struct.get('where')), Struct.get('column'));
                return [
                    ...Record.collect(
                        {
                            duplicateColumn: [
                                ...Record.values(Array.groupBy(all, Struct.get('name'))),
                                ...Record.values(
                                    Array.groupBy(
                                        all.flatMap(({ name, renamedFrom }) => Option.toArray(renamedFrom).map((alias) => ({ alias, name }))),
                                        Struct.get('alias'),
                                    ),
                                ),
                            ]
                                .filter((group) => group.length > 1)
                                .flat()
                                .map(Struct.get('name')),
                            duplicateIndex: Record.values(Array.groupBy(table.indexes, ({ parts }) => [table.name, ...parts].join('_')))
                                .filter(Predicate.isTupleOfAtLeast(2))
                                .flat()
                                .flatMap(Struct.get('keys'))
                                .map(Struct.get('column')),
                            referenceArity: table.references.filter(({ columns, key }) => columns.length !== key.length).flatMap(Struct.get('columns')),
                            unbounded: all.filter(({ refusals }) => refusals.includes('unbounded')).map(Struct.get('name')),
                            mixed: all.filter(({ refusals }) => refusals.includes('mixed')).map(Struct.get('name')),
                            generatedKey: all.filter(({ name, generated }) => Option.isSome(generated) && linked.has(name)).map(Struct.get('name')),
                            invalid: all
                                .filter(
                                    (entry) =>
                                        entry.refusals.includes('invalid') || [...Option.toArray(entry.default), ...Option.getOrElse(Record.get(conditions, entry.name), Array.empty).flatMap(({ values }) => Option.getOrElse(values, Array.empty))].some((value) => Option.isNone(Schema.decodeOption(entry.schema)(value))),
                                )
                                .map(Struct.get('name')),
                            tenant: Option.match(Option.fromUndefinedOr(engine.policy), { onNone: () => Option.toArray(table.tenant).map(({ column }) => column.name), onSome: Array.empty }),
                            fulltext: Option.match(Option.fromUndefinedOr(engine.fulltext), { onNone: () => Option.toArray(table.search).flatMap(({ columns }) => columns.map(Struct.get('name'))), onSome: Array.empty }),
                            mergeTree: Option.match(Option.fromUndefinedOr(engine.mergeTree), { onNone: () => [...Option.toArray(table.mergeTree.expires).map(Struct.get('column')), ...Option.toArray(table.mergeTree.version), ...Record.keys(table.mergeTree.codecs)], onSome: Array.empty }),
                            mergeTreeExpires: Option.toArray(table.mergeTree.expires)
                                .filter(({ after }) => engine.mergeTree === true && (!Duration.isFinite(after) || !Duration.isGreaterThan(after, Duration.zero)))
                                .map(Struct.get('column')),
                        },
                        (refusal, columns) => ReconciliationError.unsupported(table.name, refusal, columns),
                    ).flat(),
                    ...engine.refusals(table),
                ];
            }),
        ]);
    static readonly ddl = Effect.fnUntraced(function* (sql: SqlClient.SqlClient, engine: Dialect, catalog: Catalog) {
        const identifier = engine.identifier ?? Array.join('_');
        const tables = yield* Effect.forEach(
            catalog.tables,
            (declared) =>
                Effect.gen(function* () {
                    const entries = Record.values(declared.columns);
                    const quoted = (name: string): Statement.Fragment => sql`${sql(name)}`;
                    const table = quoted(declared.name);
                    const columnsByName = new Map(entries.map((entry) => [entry.name, entry]));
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
                    const formatPredicate = ({ column, negated, values }: Table['indexes'][number]['where'][number]): Statement.Fragment => {
                        const operand = resolveOperand(column);
                        return Option.match(values, {
                            onNone: () => sql.join(' ', false)([operand, negated ? 'IS NOT NULL' : 'IS NULL']),
                            onSome: (allowed) => {
                                const membership = sql`${operand} IN (${sql.literal(allowed.map((value) => UndefinedOr.match(columnsByName.get(column), { onUndefined: () => (Predicate.isNumber(value) ? `${value}` : Reconciliation.literal(value)), onDefined: (entry) => engine.constant(entry, value) })).join(', '))})`;
                                return negated ? sql`(${membership}) IS NOT TRUE` : membership;
                            },
                        });
                    };
                    const buildCheck = (entry: Column, subject: Statement.Fragment) =>
                        Option.liftPredicate(
                            [
                                ...(Array.isReadonlyArrayNonEmpty(entry.literals) ? [sql`${subject} IN (${sql.literal(entry.literals.map((value) => engine.constant(entry, value)).join(', '))})`] : []),
                                ...(entry.kind === 'integer' && !entry.stringEncoded ? [sql`${subject} BETWEEN ${sql.literal(`${-Number.MAX_SAFE_INTEGER} AND ${Number.MAX_SAFE_INTEGER}`)}`] : []),
                                ...entry.bounds.map(
                                    Column.Bound.$match({
                                        Compare: (bound) => {
                                            const target = bound.subject === 'codePoints' ? engine.codePoints(sql, subject) : subject;
                                            return Predicate.isNumber(bound.value) ? sql.join(' ', false)([target, bound.op, `${bound.value}`]) : sql.join(' ', false)([target, bound.op, engine.constant(entry, bound.value instanceof Date ? bound.value.toISOString() : bound.value.toString())]);
                                        },
                                        MultipleOf: ({ divisor }) => sql.join(' ', false)([subject, '%', `${divisor}`, '= 0']),
                                        Cased: ({ case: casing }) => engine.cased(sql, subject, casing),
                                    }),
                                ),
                                ...engine.domain(sql, subject, entry.kind),
                            ],
                            (clauses) => Option.isNone(entry.generated) && Array.isReadonlyArrayNonEmpty(clauses),
                        ).pipe(
                            Option.map((clauses) => {
                                const condition = sql.join(' AND ', false)(clauses);
                                return { condition, text: sql`CHECK (${condition})` };
                            }),
                        );
                    const foreignKeysFor = (target: (name: string) => Statement.Fragment) =>
                        declared.references.map((reference) => {
                            const parts = [...reference.columns, 'fkey'];
                            return {
                                name: identifier([declared.name, ...parts]),
                                parts,
                                columns: reference.columns,
                                target: reference.target,
                                onDelete: reference.onDelete,
                                text: sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(reference.columns.map(quoted))})`, 'REFERENCES', target(reference.target), sql`(${sql.csv(reference.key.map(quoted))})`, `ON DELETE ${reference.onDelete}`]),
                            };
                        });
                    const searched = Option.flatMapNullishOr(declared.search, (searchable) => engine.fulltext?.(sql, declared.name, searchable));
                    const definitions = yield* Effect.forEach(
                        entries,
                        (entry) =>
                            Effect.gen(function* () {
                                const type = engine.type(entry);
                                const defaultSql = Option.map(entry.default, (value) => engine.constant(entry, value));
                                const name = quoted(entry.name);
                                const checkParts = [entry.name, 'check'];
                                const checkName = { name: identifier([declared.name, ...checkParts]), parts: checkParts };
                                const check = buildCheck(entry, name);
                                const parts = [type, ...entry.pipe(formatGenerated, Option.toArray).map((expression) => engine.generatedClause(sql, expression)), ...(entry.nullable ? [] : ['NOT NULL']), ...Option.toArray(defaultSql).map((value) => `DEFAULT ${value}`)];
                                const identity = { origin: Option.getOrElse(entry.renamedFrom, () => entry.name), generation: entry.generation };
                                const [digestInput] = sql`${sql.join(' ', false)([...parts, ...Option.toArray(buildCheck(entry, sql.literal('subject'))).map(Struct.get('text'))])}`.compile(true);
                                const constrained = check.pipe(
                                    Option.zipWith(Option.fromUndefinedOr(engine.constraint), ({ text }, format) => format(sql, checkName.name, text)),
                                    Option.toArray,
                                );
                                const render = (marked: ReturnType<Dialect['comment']>) => sql.join(' ', false)([sql`${name}${marked.inline ?? sql.literal('')}`, ...parts, ...constrained, ...(marked.trailing ?? [])]);
                                const digest = yield* Reconciliation.digest(digestInput);
                                const comment = engine.comment(sql, entry.name, { ...identity, digest });
                                return {
                                    column: entry,
                                    type,
                                    check: Option.map(check, Struct.assign(checkName)),
                                    defaultSql,
                                    identity,
                                    digest,
                                    comment,
                                    written: (held: Identity) => render(engine.comment(sql, entry.name, { ...held, digest })),
                                    text: render(comment),
                                };
                            }),
                        { concurrency: 'unbounded' },
                    );
                    const identity = { origin: Option.getOrElse(declared.renamedFrom, () => declared.name), generation: Array.countBy(catalog.retired, Equal.equals(declared.name)) };
                    return {
                        declared,
                        table,
                        staging: `${declared.name}__rebuild`,
                        identity,
                        definitions,
                        foreignKeys: foreignKeysFor(quoted),
                        indexes: [
                            ...declared.indexes
                                .filter(({ method }) => engine.methods.includes(method))
                                .map((index): TableIndex => {
                                    const { keys, unique, include, where, method, parts } = index;
                                    const name = identifier([declared.name, ...parts]);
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
                                    return {
                                        name,
                                        parts,
                                        extensions: Array.dedupe(columns.flatMap(Struct.get('extensions'))),
                                        configuration: Option.none(),
                                        text: (modifiers: readonly string[], target?: (name: string) => Statement.Fragment) =>
                                            sql`${sql.join(' ', false)(['CREATE', ...(unique ? ['UNIQUE'] : []), 'INDEX', ...modifiers, quoted(name), 'ON', target === undefined ? table : target(declared.name), ...(method === 'btree' ? [] : ['USING', method]), sql`(${keyList})`, ...covering.clause, ...filterClause])}`,
                                        declared: Option.some(index),
                                    };
                                }),
                            ...Option.match(searched, { onNone: Array.empty, onSome: ({ indexes }) => indexes.map((index): TableIndex => ({ ...index, declared: Option.none() })) }),
                        ],
                        virtual: Option.flatMap(searched, Struct.get('virtual')),
                        policy: Option.flatMapNullishOr(declared.tenant, (tenant) => engine.policy?.(sql, declared.name, tenant)),
                        comments: [...(engine.comment(sql, declared.name, identity).statements?.(table, Option.none()) ?? []), ...definitions.flatMap(({ column, comment }) => comment.statements?.(table, Option.some(column.name)) ?? [])],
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
                            const constraints = Array.fromNullishOr(engine.constraint).flatMap((format) =>
                                foreignKeysFor(target)
                                    .filter(inline)
                                    .map(({ name, text }) => format(sql, name, text)),
                            );
                            const marked = engine.comment(sql, declared.name, claimed.identity);
                            return sql`${sql.join(' ', false)([sql`CREATE TABLE ${target(declared.name)}${marked.inline ?? sql.literal('')} (${sql.csv([...columns, ...elements, primary, ...constraints])})${engine.suffix?.(sql, declared) ?? sql.literal('')}`, ...(marked.trailing ?? [])])}`;
                        },
                    };
                }),
            { concurrency: 'unbounded' },
        );
        return { tables, diff: <T extends ObservedTable>(observed: readonly T[]): Reconciliation<T> => new Reconciliation<T>({ sql, engine, catalog, tables, identifier }, observed) };
    });

    // --- [INSTANCE]

    readonly created: ReturnType<typeof orderCreated>;
    readonly matched: readonly MatchedTable<L>[];
    readonly removed: readonly string[];
    readonly populated: Effect.Effect<readonly string[], SqlError.SqlError>;
    readonly #sql: SqlClient.SqlClient;
    readonly #engine: Dialect;
    readonly #undeclaredTables: readonly L[];
    readonly #byLiveName: ReadonlyMap<string, MatchedTable<L>>;

    private constructor({ sql, engine, catalog, tables, identifier }: { readonly sql: SqlClient.SqlClient; readonly engine: Dialect; readonly catalog: Catalog; readonly tables: readonly CompiledTable[]; readonly identifier: (parts: readonly string[]) => string }, observed: readonly L[]) {
        this.#sql = sql;
        this.#engine = engine;
        const located = matchLive(
            observed,
            catalog.retired,
            tables.map((table) => ({ table, name: table.declared.name, renamedFrom: table.declared.renamedFrom, identity: table.identity })),
        );
        const [matchedFound, createdFound] = Array.partition(located.found, (entry) => Option.match(entry.row, { onNone: () => Result.fail(entry.item.table), onSome: (live) => Result.succeed({ ...entry, live }) }));
        const matched = matchedFound.map((found) => diffTable(identifier, found));
        const removed = located.retiring.map(Struct.get('name'));
        const accountedTables = new Set(Iterator.concat(removed, located.matched.map(Struct.get('name'))));
        this.created = orderCreated(createdFound);
        this.matched = matched;
        this.removed = removed;
        this.#undeclaredTables = observed.filter(({ name }) => !accountedTables.has(name));
        this.populated = Effect.filter(
            matched.filter(({ required }) => Array.isReadonlyArrayNonEmpty(required)).map(({ live }) => live.name),
            (name) => Effect.map(Reconciliation.#isPopulated(name).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die)), Struct.get('populated')),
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
                    ReconciliationError.finding(
                        declared.name,
                        required.map(({ column }) => column.name),
                        { _tag: 'Required' },
                    ),
                ),
            ...this.matched.filter(Struct.get('owned')).flatMap((entry) =>
                ReconciliationError.finding(
                    entry.declared.name,
                    entry.fields.filter((field) => field.owned && !field.definition.column.retype && parts.drifted(entry, field)).map(({ definition }) => definition.column.name),
                    { _tag: 'Retype' },
                ),
            ),
            ...this.#undeclaredTables.flatMap(({ name, references }) => references.filter(({ target }) => dropped.has(target)).flatMap(({ columns, target }) => ReconciliationError.finding(name, columns, { _tag: 'RetainedReference', target }))),
            ...this.matched.flatMap((entry) => {
                const declaredLinks = HashSet.fromIterable(entry.foreignKeys.map(Struct.get('columns')));
                const droppingNames = new Set(entry.dropping.map(Struct.get('name')));
                return entry.live.references.flatMap(({ columns, target }) => {
                    const linked = Array.map(columns, entry.renamed);
                    return removedSet.has(target) && droppingNames.isDisjointFrom(new Set(columns)) && !HashSet.has(declaredLinks, linked) ? ReconciliationError.finding(entry.declared.name, linked, { _tag: 'RetainedReference', target }) : [];
                });
            }),
            ...parts.findings,
        ];
        const planned = {
            preamble: parts.preamble,
            statements: [
                ...parts.opening,
                ...this.removed.map((name) => this.#sql`DROP TABLE ${this.#sql(name)}`),
                ...this.matched.filter(({ live, declared }) => live.name !== declared.name).map(({ live, table }) => this.#engine.rename(this.#sql, live.name, table)),
                ...this.matched.flatMap(({ live, table, renames }) => (replacedSet.has(live.name) ? [] : renames.map(({ from, to }) => this.#sql`ALTER TABLE ${table} RENAME COLUMN ${this.#sql(from)} TO ${this.#sql(to)}`))),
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
const diffTable = <L extends ObservedTable>(
    identifier: (parts: readonly string[]) => string,
    { item: { table }, live, owned, identity, recorded }: { readonly item: { readonly table: CompiledTable }; readonly live: L; readonly owned: boolean; readonly identity: Identity; readonly recorded: Option.Option<Identity> },
) => {
    const columns: readonly L['columns'][number][] = live.columns;
    const matchedColumns = matchLive(
        columns,
        table.declared.retired.columns,
        table.definitions.map((definition) => ({ definition, name: definition.column.name, renamedFrom: definition.column.renamedFrom, identity: definition.identity })),
    );
    const fields = matchedColumns.found.map((match) => ({
        definition: match.item.definition,
        found: match.row,
        owned: match.owned,
        identity: match.identity,
        recorded: match.recorded,
        metadata: { ...match.identity, digest: match.item.definition.digest },
        recordedDigest: Option.flatMapNullishOr(match.recorded, Struct.get('digest')),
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
    const added = Array.sortWith(fields.filter(({ found }) => Option.isNone(found)).map(Struct.get('definition')), ({ column }) => Option.exists(column.generated, Column.Generated.$is('Where')), Order.Boolean);
    return {
        ...table,
        live,
        owned,
        identity,
        recorded,
        fields,
        dropping,
        retained: columns.filter(({ name }) => !accounted.has(name)),
        renames,
        renamed: (name: string) => renamed.get(name) ?? name,
        added,
        required: added.filter(({ column }) => !column.nullable && Option.isNone(column.default) && Option.isNone(column.generated)),
        previousIdentifier: (parts: readonly string[]) => identifier([live.name, ...parts.map((name) => original.get(name) ?? name)]),
        retiredIndexes: table.declared.retired.indexes.map((parts) => identifier([live.name, ...parts])),
    };
};
const orderCreated = (unordered: readonly CompiledTable[]) => {
    const positions = new Map(unordered.map(({ declared }, index) => [declared.name, index]));
    const nodes = unordered.map((data, index) => ({ index, data }));
    const edges = unordered
        .flatMap((entry, target) =>
            Array.filterMap(entry.foreignKeys, (data) => {
                const source = positions.get(data.target);
                return source === undefined || source === target ? Result.failVoid : Result.succeed({ source, target, data });
            }),
        )
        .map((edge, index) => ({ ...edge, index }));
    const componentOf = new Map(Graph.stronglyConnectedComponents(Graph.fromSnapshot({ type: 'directed', nodes, edges })).flatMap((component, group) => component.map((node) => [node, group] as const)));
    const [acyclic, cyclic] = Array.partition(edges, (edge) => (componentOf.get(edge.source) === componentOf.get(edge.target) ? Result.fail(edge) : Result.succeed(edge)));
    const deferredByChild = Map.groupBy(cyclic, Struct.get('target'));
    return Iterator.from(Graph.entries(Graph.topo(Graph.fromSnapshot({ type: 'directed', nodes, edges: acyclic }))))
        .map(([index, entry]) => ({ ...entry, deferred: (deferredByChild.get(index) ?? []).map(Struct.get('data')) }))
        .toArray();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reconciliation };
