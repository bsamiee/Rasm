import { Array, Effect, Equal, Filter, Function, Graph, HashSet, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { SqlClient, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import type { Database } from '#/database';
import { DatabaseError } from '#/errors';
import { Column } from '#/schema/column';
import type { ObjectIdentity } from '#/schema/object-identity';
import type { TableDefinition } from '#/schema/table-definition';
import type { SqlDialect } from '#/sql-dialect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ObservedTable {
    readonly name: string;
    readonly identity: Option.Option<ObjectIdentity>;
    readonly columns: readonly (Pick<ObservedTable, 'name' | 'identity'> & { readonly sources?: readonly string[] })[];
    readonly references: readonly { readonly columns: Array.NonEmptyReadonlyArray<string>; readonly target: string }[];
}
type DdlCompiler = SqlDialect['Service']['ddl'];
type Plan = Effect.Success<ReturnType<SqlDialect['Service']['plan']>>;
type TableIndex = ReturnType<NonNullable<DdlCompiler['fulltext']>>['indexes'][number] & { readonly declared: Option.Option<TableDefinition['indexes'][number]> };
type CompiledTable = Effect.Success<ReturnType<typeof Reconciliation.compile>>['tables'][number];
type MatchedTable<L extends ObservedTable> = ReturnType<typeof diffTable<L>>;

class Reconciliation<L extends ObservedTable = ObservedTable> {
    static readonly dependencies = <T extends { readonly declared: Pick<TableDefinition, 'name'>; readonly foreignKeys: readonly { readonly target: string }[] }>(tables: readonly T[]) => {
        const positions = new Map(tables.map(({ declared }, index) => [declared.name, index]));
        const edges = tables.flatMap((table, target) => {
            const keys: readonly T['foreignKeys'][number][] = table.foreignKeys;
            return Array.filterMap(keys, (data) => {
                const source = positions.get(data.target);
                return source === undefined || source === target ? Result.failVoid : Result.succeed({ source, target, data });
            });
        });
        return { type: 'directed', nodes: tables.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, index })) } as const;
    };
    static readonly #isPopulated = SqlSchema.findOne({ Request: Schema.String, Result: Schema.Struct({ populated: Schema.BooleanFromBit }), execute: (name) => SqlClient.SqlClient.use((sql) => sql`SELECT EXISTS (SELECT 1 FROM ${sql(name)}) AS populated`) });
    static readonly quoteLiteral = (text: string) => `'${text.replaceAll("'", "''")}'`;
    static readonly digest = (text: string): Effect.Effect<string> => Digest.Digest.use((digest) => digest.digestHex(Digest.sha256, new TextEncoder().encode(text))).pipe(Effect.provide(Digest.layerWebCrypto));
    static readonly verify = (driver: string, ddl: DdlCompiler, { tables }: ReturnType<Database['define']>) =>
        DatabaseError.refuse('Unsupported', driver, [
            ...Record.values(Array.groupBy(tables, Struct.get('name'))).map((group) => ({ table: group[0].name, option: 'tables' as const, columns: group.length > 1 ? group.flatMap(Struct.get('key')) : [], detail: 'belong to two tables of one name' })),
            ...tables.flatMap((table) => {
                const all = table.columns;
                const keyAndReferenceColumns = new Set(Iterator.concat(table.key, table.references.flatMap(Struct.get('columns'))));
                const computed = all.flatMap(({ generated }) => Option.toArray(Option.filter(generated, Column.Generated.$is('Where'))));
                const conditions = Map.groupBy([...table.indexes, ...computed].flatMap(Struct.get('where')), Struct.get('column'));
                const namesWhere = (test: Predicate.Predicate<Column>) => all.filter(test).map(Struct.get('name'));
                const duplicatesOf = <A>(items: readonly A[], claimOf: (item: A) => string) => Record.values(Array.groupBy(items, claimOf)).flatMap((group) => (group.length > 1 ? group : []));
                const tableFindings: ReturnType<DdlCompiler['verify']> = [
                    {
                        option: 'fields',
                        columns: [
                            ...duplicatesOf(all, Struct.get('name')),
                            ...duplicatesOf(
                                all.flatMap(({ name, renamedFrom }) => Option.toArray(renamedFrom).map((claim) => ({ claim, name }))),
                                Struct.get('claim'),
                            ),
                        ].map(Struct.get('name')),
                        detail: 'share a name',
                    },
                    { option: 'fields', columns: namesWhere(({ findings }) => findings.includes('unbounded')), detail: 'admit NaN and infinity which Schema.Finite and Schema.Int exclude' },
                    { option: 'fields', columns: namesWhere(({ findings }) => findings.includes('mixed')), detail: 'mix types one column stores apart' },
                    {
                        option: 'defaults',
                        columns: namesWhere(({ name, schema, default: defaultValue }) => [...Option.toArray(defaultValue), ...(conditions.get(name) ?? []).flatMap(({ values }) => Option.getOrElse(values, Array.empty))].some((value) => Option.isNone(Schema.decodeOption(schema)(value)))),
                        detail: 'or conditions hold a value their field refuses',
                    },
                    { option: 'generated', columns: namesWhere(({ name, generated }) => Option.isSome(generated) && keyAndReferenceColumns.has(name)), detail: 'belong to a key or reference' },
                    { option: 'indexes', columns: duplicatesOf(table.indexes, ({ parts }) => parts.join('_')).flatMap(({ keys }) => keys.map(Struct.get('column'))), detail: 'share a name' },
                    { option: 'references', columns: table.references.filter(({ columns, key }) => columns.length !== key.length).flatMap(Struct.get('columns')), detail: 'differ in number from the key they reference' },
                    { option: 'tenant', columns: ddl.policy === undefined ? Option.toArray(table.tenant).map(({ column }) => column.name) : [], detail: 'needs row policies which PostgreSQL alone has' },
                    { option: 'fulltext', columns: ddl.fulltext === undefined ? Option.toArray(table.fulltext).flatMap(({ columns }) => columns.map(Struct.get('name'))) : [], detail: 'needs text search this driver lacks' },
                    { option: 'mergeTree', columns: ddl.mergeTree === undefined ? [...Option.toArray(table.mergeTree.ttl).map(Struct.get('column')), ...Option.toArray(table.mergeTree.version), ...Record.keys(table.mergeTree.codecs)] : [], detail: 'needs ClickHouse' },
                    ...ddl.verify(table),
                ];
                return tableFindings.map((finding) => ({ table: table.name, ...finding }));
            }),
        ]);
    static readonly compile = Effect.fnUntraced(function* (sql: SqlClient.SqlClient, ddl: DdlCompiler, database: ReturnType<Database['define']>) {
        const identifier = ddl.identifier ?? Array.join('_');
        const quoted = (name: string): Statement.Fragment => sql`${sql(name)}`;
        const tables = yield* Effect.forEach(
            database.tables,
            Effect.fnUntraced(function* (declared) {
                const entries = declared.columns;
                const table = quoted(declared.name);
                const formatGenerated = (entry: Column): Option.Option<Statement.Fragment> => Option.map(entry.generated, Column.Generated.$match({ Path: (spec) => ddl.generatedExpression(sql, entry, spec), Where: ({ where }) => sql.join(' AND ', false)(where.map(formatPredicate)) }));
                const resolveOperand = (name: string): Statement.Fragment => Option.match(Option.all([Option.fromUndefinedOr(ddl.indexExpression), Option.flatMap(declared.column(name), formatGenerated)]), { onNone: () => quoted(name), onSome: ([format, expression]) => format(sql, expression) });
                const formatPredicate = ({ column, negated, values }: TableDefinition['indexes'][number]['where'][number]): Statement.Fragment => {
                    const operand = resolveOperand(column);
                    return Option.match(values, {
                        onNone: () => sql.join(' ', false)([operand, negated ? 'IS NOT NULL' : 'IS NULL']),
                        onSome: (allowed) => {
                            const constants = Option.toArray(declared.column(column)).flatMap((entry) => allowed.map((value) => ddl.constant(entry, value)));
                            const membership = sql`${operand} IN (${sql.literal(constants.join(', '))})`;
                            return negated ? sql`(${membership}) IS NOT TRUE` : membership;
                        },
                    });
                };
                const buildCheck = (entry: Column, subject: Statement.Fragment) =>
                    Option.liftPredicate(
                        [
                            ...(Array.isReadonlyArrayNonEmpty(entry.literals) ? [sql`${subject} IN (${sql.literal(entry.literals.map((value) => ddl.constant(entry, value)).join(', '))})`] : []),
                            ...(entry.kind === 'integer' && !entry.stringEncoded ? [sql`${subject} BETWEEN ${sql.literal(`${Number.MIN_SAFE_INTEGER} AND ${Number.MAX_SAFE_INTEGER}`)}`] : []),
                            ...entry.bounds.map(
                                Column.Bound.$match({
                                    Compare: ({ op, value, subject: measured }) => {
                                        const limit = Predicate.isDate(value) ? value.toISOString() : `${value}`;
                                        return sql.join(' ', false)([measured === 'codePoints' ? ddl.codePoints(sql, subject) : subject, op, Predicate.isNumber(value) ? limit : ddl.constant(entry, limit)]);
                                    },
                                    MultipleOf: ({ divisor }) => sql.join(' ', false)([subject, '%', `${divisor}`, '= 0']),
                                    Cased: ({ case: casing }) => ddl.caseCheck(sql, subject, casing),
                                }),
                            ),
                            ...ddl.domainChecks(sql, subject, entry.kind),
                        ],
                        (clauses) => Option.isNone(entry.generated) && Array.isReadonlyArrayNonEmpty(clauses),
                    ).pipe(
                        Option.map((clauses) => {
                            const condition = sql.join(' AND ', false)(clauses);
                            return { condition, text: sql`CHECK (${condition})` };
                        }),
                    );
                const foreignKeysFor = (target: (name: string) => Statement.Fragment) =>
                    declared.references.map(({ key, ...reference }) => {
                        const parts = [...reference.columns, 'fkey'];
                        return { ...reference, to: key, name: identifier([declared.name, ...parts]), parts, text: sql.join(' ', false)(['FOREIGN KEY', sql`(${sql.csv(reference.columns.map(quoted))})`, 'REFERENCES', target(reference.target), sql`(${sql.csv(key.map(quoted))})`, `ON DELETE ${reference.onDelete}`]) };
                    });
                const fulltext = Option.flatMapNullishOr(declared.fulltext, (fulltextDefinition) => ddl.fulltext?.(sql, declared.name, fulltextDefinition));
                const definitions = yield* Effect.forEach(
                    entries,
                    Effect.fnUntraced(function* (entry) {
                        const type = ddl.type(entry);
                        const defaultSql = Option.map(entry.default, (value) => ddl.constant(entry, value));
                        const name = quoted(entry.name);
                        const checkParts = [entry.name, 'check'];
                        const check = Option.map(buildCheck(entry, name), Struct.assign({ name: identifier([declared.name, ...checkParts]), parts: checkParts }));
                        const clauses = [type, ...Option.toArray(formatGenerated(entry)).map((expression) => ddl.generatedClause(sql, expression)), ...(entry.nullable ? [] : ['NOT NULL']), ...Option.toArray(defaultSql).map((value) => `DEFAULT ${value}`)];
                        const [definitionSql] = sql`${sql.join(' ', false)([...clauses, ...Option.toArray(buildCheck(entry, sql.literal('subject'))).map(Struct.get('text'))])}`.compile(true);
                        const digest = yield* Reconciliation.digest(definitionSql);
                        const constraints = Option.toArray(check).flatMap(({ name: label, text }) => ddl.constraint?.(sql, label, text) ?? []);
                        const identity = { origin: Option.getOrElse(entry.renamedFrom, () => entry.name), generation: entry.generation };
                        const comment = ddl.comment(sql, entry.name, { ...identity, digest });
                        const render = ({ inline = sql.literal(''), trailing = [] }: typeof comment) => sql.join(' ', false)([sql`${name}${inline}`, ...clauses, ...constraints, ...trailing]);
                        return { column: entry, type, check, defaultSql, identity, digest, comment, text: render(comment), textFor: (objectIdentity: ObjectIdentity) => render(ddl.comment(sql, entry.name, { ...objectIdentity, digest })) };
                    }),
                    { concurrency: 'unbounded' },
                );
                const identity = { origin: Option.getOrElse(declared.renamedFrom, () => declared.name), generation: Array.countBy(database.retired, Equal.equals(declared.name)) };
                return {
                    declared,
                    table,
                    staging: `${declared.name}__rebuild`,
                    identity,
                    definitions,
                    foreignKeys: foreignKeysFor(quoted),
                    indexes: [
                        ...declared.indexes
                            .filter(({ method }) => ddl.indexMethods.includes(method))
                            .map((index): TableIndex => {
                                const { keys, unique, where, method, parts } = index;
                                const name = identifier([declared.name, ...parts]);
                                const covering = ddl.covering?.(sql, index) ?? { keys: [], clause: [] };
                                const columns = keys.map(({ column, casefold }) => {
                                    const opclass = Option.toArray(Option.flatMapNullishOr(declared.column(column), ({ kind }) => ddl.opclass?.(method, kind))).flatMap(Option.toArray);
                                    return { text: sql.join(' ', false)([casefold ? ddl.casefold(sql, column) : resolveOperand(column), ...opclass.map(Struct.get('name'))]), extensions: opclass.flatMap(Struct.get('extensions')) };
                                });
                                const keyList = sql.csv([...columns.map(Struct.get('text')), ...covering.keys]);
                                const filter = Array.isReadonlyArrayNonEmpty(where) ? [sql`WHERE ${sql.join(' AND ', false)(where.map(formatPredicate))}`] : [];
                                return {
                                    name,
                                    parts,
                                    extensions: Array.dedupe(columns.flatMap(Struct.get('extensions'))),
                                    configuration: Option.none(),
                                    text: (modifiers, target = quoted) => sql`${sql.join(' ', false)(['CREATE', ...(unique ? ['UNIQUE'] : []), 'INDEX', ...modifiers, quoted(name), 'ON', target(declared.name), ...(method === 'btree' ? [] : ['USING', method]), sql`(${keyList})`, ...covering.clause, ...filter])}`,
                                    declared: Option.some(index),
                                };
                            }),
                        ...Option.toArray(fulltext).flatMap(({ indexes }) => indexes.map((index): TableIndex => ({ ...index, declared: Option.none() }))),
                    ],
                    virtual: Option.flatMap(fulltext, Struct.get('virtual')),
                    policy: Option.flatMapNullishOr(declared.tenant, (tenant) => ddl.policy?.(sql, declared.name, tenant)),
                    comments: [...(ddl.comment(sql, declared.name, identity).statements?.(table, Option.none()) ?? []), ...definitions.flatMap(({ column, comment }) => comment.statements?.(table, Option.some(column.name)) ?? [])],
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
                        readonly claimed?: { readonly identity: ObjectIdentity; readonly fields: readonly { readonly definition: { readonly column: { readonly name: string } }; readonly identity: ObjectIdentity }[] };
                    } = {}) => {
                        const identities = new Map(claimed.fields.map((field) => [field.definition.column.name, field.identity]));
                        const columns = definitions.map((definition) => definition.textFor(identities.get(definition.column.name) ?? definition.identity));
                        const primary = sql`PRIMARY KEY (${sql.csv(declared.key.map(quoted))}${sql.literal(autoincrement ? ' AUTOINCREMENT' : '')})`;
                        const constraints = foreignKeysFor(target)
                            .filter(inline)
                            .flatMap(({ name, text }) => ddl.constraint?.(sql, name, text) ?? []);
                        const comment = ddl.comment(sql, declared.name, claimed.identity);
                        return sql`${sql.join(' ', false)([sql`CREATE TABLE ${target(declared.name)}${comment.inline ?? sql.literal('')} (${sql.csv([...columns, ...elements, primary, ...constraints])})${ddl.tableOptions?.(sql, declared) ?? sql.literal('')}`, ...(comment.trailing ?? [])])}`;
                    },
                };
            }),
            { concurrency: 'unbounded' },
        );
        return { tables, diff: <T extends ObservedTable>(observed: readonly T[]): Reconciliation<T> => new Reconciliation<T>({ sql, ddl, database, tables, identifier }, observed) };
    });

    readonly created: ReturnType<typeof orderCreated>;
    readonly matched: readonly MatchedTable<L>[];
    readonly removed: readonly string[];
    readonly populated: Effect.Effect<readonly string[], SqlError.SqlError>;
    readonly #sql: SqlClient.SqlClient;
    readonly #ddl: DdlCompiler;
    readonly #identifier: (parts: readonly string[]) => string;
    readonly #undeclaredTables: readonly L[];
    readonly #byLiveName: ReadonlyMap<string, MatchedTable<L>>;

    private constructor({ sql, ddl, database, tables, identifier }: { readonly sql: SqlClient.SqlClient; readonly ddl: DdlCompiler; readonly database: ReturnType<Database['define']>; readonly tables: readonly CompiledTable[]; readonly identifier: (parts: readonly string[]) => string }, observed: readonly L[]) {
        this.#sql = sql;
        this.#ddl = ddl;
        this.#identifier = identifier;
        const tableMatches = matchLive(observed, { retired: database.retired, declared: tables, nameOf: ({ declared }) => declared.name });
        const [matched, created] = Array.partition(tableMatches.matches, ({ item, liveRow, ...claim }) => Option.match(liveRow, { onNone: () => Result.fail(item), onSome: (live) => Result.succeed(diffTable({ ...claim, table: item, live }, identifier)) }));
        this.created = orderCreated(created);
        this.matched = matched;
        this.removed = tableMatches.retiring.map(Struct.get('name'));
        const accountedTables = new Set(Iterator.concat(this.removed, tableMatches.claimed));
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

    plan({
        preamble,
        prerequisites,
        statements,
        concurrent,
        runConcurrent,
        findings,
        replaced,
        populated,
        undeclared,
        drifted,
    }: Omit<Plan, 'undeclared'> & {
        readonly prerequisites: Plan['statements'];
        readonly findings: Parameters<typeof DatabaseError.refuse>[2];
        readonly replaced: readonly string[];
        readonly populated: readonly string[];
        readonly undeclared: Pick<Plan['undeclared'], 'indexes' | 'references'> & Partial<Pick<Plan['undeclared'], 'policies'>>;
        readonly drifted: (entry: MatchedTable<L>, field: MatchedTable<L>['fields'][number]) => boolean;
    }) {
        const replacedSet = new Set(replaced);
        const populatedSet = new Set(populated);
        const removedSet = new Set(this.removed);
        const droppedNames = removedSet.union(replacedSet);
        const referenceFinding = (table: string, columns: readonly string[], target: string) => ({ table, option: 'references' as const, columns, target, detail: `name the retired table ${target}` });
        const planned = {
            preamble,
            statements: [
                ...prerequisites,
                ...this.removed.map((name) => this.#sql`DROP TABLE ${this.#sql(name)}`),
                ...orderRenames(
                    this.matched.filter(({ live, declared }) => live.name !== declared.name).map(({ live, declared }) => ({ from: live.name, to: declared.name })),
                    this.#identifier,
                ).map(({ from, to }) => this.#ddl.rename(this.#sql, from, this.#sql`${this.#sql(to)}`)),
                ...this.matched.flatMap(({ live, table, renames }) => (replacedSet.has(live.name) ? [] : orderRenames(renames, this.#identifier).map(({ from, to }) => this.#sql`ALTER TABLE ${table} RENAME COLUMN ${this.#sql(from)} TO ${this.#sql(to)}`))),
                ...statements,
            ],
            concurrent,
            runConcurrent,
            undeclared: { tables: this.#undeclaredTables.map(Struct.get('name')), columns: this.matched.flatMap(({ declared, retained }) => retained.map(({ name }) => ({ table: declared.name, column: name }))), policies: [], ...undeclared },
        };
        return DatabaseError.refuse('Conflicting', this.#sql.driver, [
            ...this.matched.flatMap(({ live, declared, required }) => (populatedSet.has(live.name) ? [{ table: declared.name, option: 'defaults' as const, columns: required.map(({ column }) => column.name), detail: 'miss a value for the rows stored' }] : [])),
            ...this.matched.flatMap((entry) =>
                entry.owned ? [{ table: entry.declared.name, option: 'retype' as const, columns: entry.fields.flatMap((field) => (field.owned && !field.definition.column.retype && drifted(entry, field) ? [field.definition.column.name] : [])), detail: 'misses columns stored under another definition' }] : [],
            ),
            ...this.#undeclaredTables.flatMap(({ name, references }) => references.flatMap(({ columns, target }) => (droppedNames.has(target) ? [referenceFinding(name, columns, target)] : []))),
            ...this.matched.flatMap((entry) => {
                const declaredLinks = HashSet.fromIterable(entry.foreignKeys.map(Struct.get('columns')));
                const dropping = new Set(entry.dropping.map(Struct.get('name')));
                return entry.live.references.flatMap(({ columns, target }) => {
                    const linked = Array.map(columns, entry.renamed);
                    return removedSet.has(target) && dropping.isDisjointFrom(new Set(columns)) && !HashSet.has(declaredLinks, linked) ? [referenceFinding(entry.declared.name, linked, target)] : [];
                });
            }),
            ...findings,
        ]).pipe(Effect.as(planned));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const matchLive = <R extends ObservedTable['columns'][number], D extends { readonly identity: ObjectIdentity }>(live: readonly R[], { retired, declared, nameOf }: { readonly retired: readonly string[]; readonly declared: readonly D[]; readonly nameOf: (item: D) => string }) => {
    const generations = Map.groupBy(retired, Function.identity);
    const rows = live.map((row, position) => ({ row, position, ...Option.getOrElse(row.identity, () => ({ origin: row.name, generation: 0 })) }));
    const [superseded, standing] = Array.partition(
        rows,
        Filter.fromPredicate(({ row, generation }) => generation < (generations.get(row.name)?.length ?? 0)),
    );
    const names = new Map(standing.map((entry) => [entry.row.name, entry]));
    const origins = Map.groupBy(standing, Struct.get('origin'));
    const sources = new Map(rows.map((entry) => [entry.row.name, entry]));
    const renameTargets = new Map(declared.filter((item) => item.identity.origin !== nameOf(item) && sources.has(item.identity.origin)).map((item) => [item.identity.origin, item]));
    const canRename = (item: D, path: readonly D[] = []): boolean =>
        path.includes(item) ? path.some((step) => names.get(nameOf(step))?.origin !== step.identity.origin) : !names.has(nameOf(item)) || UndefinedOr.match(renameTargets.get(nameOf(item)), { onUndefined: Function.constFalse, onDefined: (target) => canRename(target, [...path, item]) });
    const liveByName = (item: D) => Array.fromNullishOr(names.get(nameOf(item)));
    const candidatePasses: readonly ((item: D, assignedNames: HashSet.HashSet<string>) => readonly (typeof rows)[number][])[] = [
        (item) => (renameTargets.get(item.identity.origin) === item && canRename(item) ? Array.fromNullishOr(sources.get(item.identity.origin)).map((entry) => ({ ...entry, generation: item.identity.generation, origin: names.has(nameOf(item)) ? item.identity.origin : entry.origin })) : []),
        (item) => liveByName(item).filter(({ generation }) => generation === item.identity.generation),
        (item, assignedNames) =>
            liveByName(item).some(({ row }) => !HashSet.has(assignedNames, row.name))
                ? []
                : [item.identity.origin, nameOf(item)]
                      .flatMap((origin) => origins.get(origin) ?? [])
                      .filter(({ generation }) => generation === item.identity.generation)
                      .toSorted((left, right) => left.position - right.position),
        liveByName,
    ];
    const [claimed, resolved] = candidatePasses.reduce(
        ([claimedNames, items], candidates) =>
            Array.mapAccum(items, claimedNames, (assignedNames, { item, choice }) => {
                const candidate = Option.orElse(choice, () => Array.findFirst(candidates(item, assignedNames), ({ row }) => !HashSet.has(assignedNames, row.name)));
                return [Option.match(candidate, { onNone: () => assignedNames, onSome: ({ row }) => HashSet.add(assignedNames, row.name) }), { item, choice: candidate }];
            }),
        [HashSet.empty<string>(), declared.map((item) => ({ item, choice: Option.none<(typeof rows)[number]>() }))],
    );
    const matches = resolved.map(({ item, choice }) => ({
        item,
        liveRow: Option.map(choice, Struct.get('row')),
        owned: Option.exists(choice, ({ generation }) => generation === item.identity.generation),
        identity: Option.match(choice, { onNone: () => item.identity, onSome: ({ origin, generation }): ObjectIdentity => ({ origin, generation }) }),
        recorded: Option.flatMap(choice, ({ row }) => row.identity),
    }));
    return { matches, claimed, retiring: superseded.map(Struct.get('row')).filter(({ name }) => !HashSet.has(claimed, name)) };
};
const orderRenames = (renames: readonly { readonly from: string; readonly to: string }[], identifier: (parts: readonly string[]) => string): readonly { readonly from: string; readonly to: string }[] => {
    const currentNames = new Set(renames.map(Struct.get('from')));
    const [blocked, ready] = Array.partition(
        renames,
        Filter.fromPredicate(({ to }) => currentNames.has(to)),
    );
    return Array.match(ready, {
        onNonEmpty: (free) => [...free, ...orderRenames(blocked, identifier)],
        onEmpty: () =>
            Array.match(blocked, {
                onEmpty: Array.empty,
                onNonEmpty: ([{ from, to }, ...rest]) => {
                    const interim = identifier(['', to, '_renamed']);
                    return [{ from, to: interim }, ...orderRenames([...rest, { from: interim, to }], identifier)];
                },
            }),
    });
};
const diffTable = <L extends ObservedTable>({ table, live, owned, identity, recorded }: { readonly table: CompiledTable; readonly live: L; readonly owned: boolean; readonly identity: ObjectIdentity; readonly recorded: Option.Option<ObjectIdentity> }, identifier: (parts: readonly string[]) => string) => {
    const columns: readonly L['columns'][number][] = live.columns;
    const { matches, claimed, retiring } = matchLive(columns, { retired: owned ? table.declared.retired.columns : [], declared: table.definitions, nameOf: ({ column }) => column.name });
    const fields = matches.map(({ item, ...match }) => ({ ...match, definition: item, declaredIdentity: { ...match.identity, digest: item.digest }, recordedDigest: Option.flatMapNullishOr(match.recorded, Struct.get('digest')) }));
    const moves = fields.flatMap(({ definition: { column }, liveRow }) => Option.toArray(liveRow).flatMap(({ name }) => (name === column.name ? [] : [{ from: name, to: column.name }])));
    const targets = new Set(moves.map(Struct.get('to')));
    const renames = [...retiring.filter(({ name }) => targets.has(name)).map(({ name }) => ({ from: name, to: identifier(['', name, '_retired']) })), ...moves];
    const current = new Map(renames.map(({ from, to }) => [from, to]));
    const original = new Map(renames.map(({ from, to }) => [to, from]));
    const renamed = (name: string) => current.get(name) ?? name;
    const previousIdentifier = (parts: readonly string[]) => identifier([live.name, ...parts.map((name) => original.get(name) ?? name)]);
    const retiredNames = new Set(table.declared.retired.indexes.flatMap((parts) => [live.name, table.declared.name].map((name) => identifier([name, ...parts]))));
    const retiringNames = new Set(retiring.map(Struct.get('name')));
    const [orphaned, retained] = Array.partition(
        columns.filter(({ name }) => !retiringNames.has(name) && !HashSet.has(claimed, name)),
        Filter.fromPredicate(({ sources = [] }) => !retiringNames.isDisjointFrom(new Set(sources))),
    );
    const added = Array.sortWith(fields.filter(({ liveRow }) => Option.isNone(liveRow)).map(Struct.get('definition')), ({ column }) => Option.exists(column.generated, Column.Generated.$is('Where')), Order.Boolean);
    return {
        ...table,
        live,
        owned,
        identity,
        recorded,
        fields,
        severed: fields.filter(({ liveRow }) => Option.exists(liveRow, ({ sources = [] }) => !retiringNames.isDisjointFrom(new Set(sources)))),
        dropping: Array.sortWith([...orphaned, ...retiring], ({ sources = [] }) => Array.isReadonlyArrayEmpty(sources), Order.Boolean).map((row) => ({ ...row, name: renamed(row.name) })),
        retained,
        renames,
        renamed,
        added,
        required: added.filter(({ column }) => !column.nullable && Option.isNone(column.default) && Option.isNone(column.generated)),
        align: <D extends { readonly name: string; readonly parts: readonly string[] }, O extends { readonly name: string }>(desired: readonly D[], objects: readonly O[], { fits, severed = Function.constFalse }: { readonly fits: (row: O, item: D) => boolean; readonly severed?: Predicate.Predicate<O> }) => {
            const byName = new Map(objects.map((row) => [row.name, row]));
            const claims = desired.map((item) => {
                const candidates = Array.dedupe([item.name, previousIdentifier(item.parts)]).flatMap((name) => Array.fromNullishOr(byName.get(name)));
                return { item, candidates, row: Array.findFirst(candidates, (row) => !severed(row) && fits(row, item)) };
            });
            const matched = claims.flatMap(({ item, row }) => Option.toArray(row).map((match) => ({ item, row: match })));
            const matchedRows = new Set(matched.map(Struct.get('row')));
            const claimedRows = new Set(claims.flatMap(Struct.get('candidates')));
            const [obsolete, undeclared] = Array.partition(
                objects.filter((row) => !matchedRows.has(row)),
                Filter.fromPredicate((row) => claimedRows.has(row) || retiredNames.has(row.name) || severed(row)),
            );
            return {
                matched,
                undeclared,
                obsolete,
                missing: claims.filter(({ row }) => Option.isNone(row)).map(Struct.get('item')),
                renames: orderRenames(
                    matched.filter(({ item, row }) => item.name !== row.name).map(({ item, row }) => ({ from: row.name, to: item.name })),
                    identifier,
                ),
            };
        },
    };
};
const orderCreated = (unordered: readonly CompiledTable[]) => {
    const dependencies = Reconciliation.dependencies(unordered);
    const componentOf = new Map(Graph.stronglyConnectedComponents(Graph.fromSnapshot(dependencies)).flatMap((component, group) => component.map((node) => [node, group] as const)));
    const [cyclic, acyclic] = Array.partition(
        dependencies.edges,
        Filter.fromPredicate(({ source, target }) => componentOf.get(source) === componentOf.get(target)),
    );
    const deferredByChild = Map.groupBy(cyclic, Struct.get('target'));
    return Iterator.from(Graph.entries(Graph.topo(Graph.fromSnapshot({ ...dependencies, edges: acyclic }))))
        .map(([index, entry]) => ({ ...entry, deferred: (deferredByChild.get(index) ?? []).map(Struct.get('data')) }))
        .toArray();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reconciliation };
