import { Array, Effect, Filter, Formatter, Match, Option, Predicate, Record, String, Struct } from 'effect';
import { type SqlClient, type SqlConnection, Statement } from 'effect/sql';
import { Database } from '#/database';
import type { Column } from '#/schema/column';
import type { Table } from '#/schema/table';
import { SqlDialect } from '#/sql-dialect';

// --- [VALUES] --------------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;
const comparisons = { gt: '>', gte: '>=', lt: '<', lte: '<=' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Rule = string | { readonly not: string } | (Partial<Record.ReadonlyRecord<keyof typeof comparisons, string | number>> & { readonly between?: readonly [string | number, string | number] });
type Rules = Record.ReadonlyRecord<string, Rule | undefined>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Writing = SqlDialect.withCapabilities<'writes'>();
const tableStatements = ({ name, columns, key }: Pick<Table, 'name' | 'columns' | 'key'>, sql: SqlClient.SqlClient, rows: SqlDialect['Service']['rows']) => {
    const entries = Record.values(columns);
    const writable = entries.filter(({ generated }) => Option.isNone(generated));
    const byName = Record.fromIterableBy(writable, Struct.get('name'));
    const keyed = Array.filterMap(
        key,
        Filter.fromPredicateOption((part) => Record.get(byName, part)),
    );
    const unqualified = sql.literal('');
    const table = Statement.fragment([sql(name)]);
    const prefix = sql`${table}${sql.literal('.')}`;
    const keys = (scope = unqualified) => sql.csv(key.map((part) => sql`${scope}${sql(part)}`));
    const projection = (scope = unqualified) => sql.csv(entries.map((entry) => rows.read(sql, entry, scope)));
    const bound = (entry: Column, scalar: string | number) => rows.element(sql, entry, sql`${scalar.toString()}`);
    const offeredKey = sql.csv(keyed.map((entry) => rows.field(sql, entry)));
    const context = {
        sql,
        name,
        table,
        prefix,
        writable,
        aliases,
        keys,
        projection,
        offeredKey,
        returnedKey: sql.csv(keyed.map((entry) => rows.read(sql, entry, unqualified))),
        onConflictDoNothing: sql`ON CONFLICT (${keys()}) DO NOTHING`,
        insertInto: (body: string, ...clauses: readonly Statement.Fragment[]) =>
            sql`${sql.join(' ', false)([sql`INSERT INTO ${table} (${sql.csv(writable.map((entry) => Statement.fragment([sql(entry.name)])))}) SELECT ${sql.csv(writable.map((entry) => rows.field(sql, entry)))} FROM ${rows.rowSource(sql, body, offeredKey)}`, ...clauses])}`,
    };
    const predicate = (rules: Rules) =>
        sql.and(
            entries.flatMap((entry) => {
                const column = sql`${prefix}${sql(entry.name)}`;
                const listed = (body: string) => {
                    const source = rows.valueSource(sql, body);
                    return sql.or([sql`${column} IN (SELECT ${rows.element(sql, entry, sql.literal('e.value'))} FROM ${source})`, ...(entry.nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM ${source} WHERE e.value IS NULL))`] : [])]);
                };
                return Array.fromNullishOr(rules[entry.name]).map(
                    Match.type<Rule>().pipe(
                        Match.when(Predicate.isString, listed),
                        Match.when({ not: Match.string }, ({ not }): Statement.Fragment => sql`NOT coalesce(${listed(not)}, false)`),
                        Match.orElse(({ between, ...range }) =>
                            sql.and([
                                ...Record.collect(comparisons, (comparison, symbol) => Array.fromNullishOr(range[comparison]).map((scalar) => sql`${column} ${sql.literal(symbol)} ${bound(entry, scalar)}`)).flat(),
                                ...Array.fromNullishOr(between).map(([low, high]) => sql`${column} BETWEEN ${bound(entry, low)} AND ${bound(entry, high)}`),
                            ]),
                        ),
                    ),
                );
            }),
        );
    return {
        streaming: rows.streaming,
        select: ({ where, order, limit, offset, per }: { readonly where: Rules; readonly order: readonly { readonly name: string; readonly descending: boolean }[]; readonly limit: Option.Option<number>; readonly offset: Option.Option<number>; readonly per: Option.Option<string> }) => {
            const ordering = (scope: Statement.Fragment) => sql.csv([...order.map((entry) => (entry.descending ? sql`${scope}${sql(entry.name)} DESC` : sql`${scope}${sql(entry.name)}`)), keys(scope)]);
            const skip = Option.getOrElse(offset, () => 0);
            const paging = limit.pipe(
                Option.map((count) => sql`LIMIT ${count} OFFSET ${skip}`),
                Option.orElse(() => Option.map(offset, (skipped) => sql.onDialectOrElse({ sqlite: () => sql`LIMIT -1 OFFSET ${skipped}`, orElse: () => sql`OFFSET ${skipped} ROWS` }))),
                Option.getOrElse(() => unqualified),
            );
            return Option.match(Option.all([limit, per]), {
                onNone: () => sql`SELECT ${projection()} FROM ${table} WHERE ${predicate(where)} ORDER BY ${ordering(prefix)} ${paging}`,
                onSome: ([count, partition]) => {
                    const outer = sql.literal('t.');
                    const position = sql('#position');
                    return sql`SELECT ${projection(outer)} FROM (SELECT ${sql.csv(entries.map((entry) => sql`${prefix}${sql(entry.name)}`))}, ROW_NUMBER() OVER (PARTITION BY ${prefix}${sql(partition)} ORDER BY ${ordering(prefix)}) AS ${position} FROM ${table} WHERE ${predicate(where)}) t WHERE t.${position} > ${skip} AND t.${position} <= ${skip + count} ORDER BY ${sql.csv([sql`${outer}${sql(partition)}`, ordering(outer)])}`;
                },
            });
        },
        count: (where: Rules) => sql`SELECT COUNT(*) AS ${sql('count')} FROM ${table} WHERE ${predicate(where)}`,
        exists: (where: Rules) => sql`SELECT 1 AS ${sql('present')} FROM ${table} WHERE ${predicate(where)} LIMIT 1`,
        insert: (offered: readonly Record.ReadonlyRecord<string, unknown>[]) => rows.insert(context, Formatter.formatJson(offered), offered),
        upsert: (body: string, set: readonly Column[]) => Writing.use(({ writes }) => Database.atomic(writes.upsert(context, body, set))).pipe(Effect.map(Array.flatMap(Array.map(({ [aliases.inserted.value]: inserted, ...returned }: SqlConnection.Row) => ({ key: returned, inserted }))))),
        ensure: (body: string) => Writing.use(({ writes }) => Database.atomic(writes.ensure(context, body))).pipe(Effect.map(Array.lastNonEmpty)),
        update: (where: Rules, patch: Record.ReadonlyRecord<string, string | number | null | undefined>) =>
            Effect.andThen(
                Writing,
                sql`UPDATE ${table} SET ${sql.csv(
                    writable.flatMap((entry) => {
                        const scalar = patch[entry.name];
                        return scalar === undefined ? [] : [sql`${sql(entry.name)} = ${scalar === null ? sql.literal('NULL') : bound(entry, scalar)}`];
                    }),
                )} WHERE ${predicate(where)} RETURNING ${projection()}`,
            ),
        delete: (where: Rules) => Effect.andThen(Writing, sql`DELETE FROM ${table} WHERE ${predicate(where)} RETURNING ${projection()}`),
        search: (fulltext: Option.Option.Value<Table['fulltext']>, { text, limit, marks }: { readonly text: string; readonly limit: number; readonly marks?: { readonly open: string; readonly close: string } | undefined }) =>
            String.hasNonWhitespace(text)
                ? SqlDialect.withCapabilities<'search'>()
                      .use(({ search }) => search(context, { fulltext, text, pattern: `%${text.replaceAll(/[%\\_]/gv, globalThis.String.raw`\$&`)}%`, marks: Option.fromUndefinedOr(marks), limit }))
                      .pipe(Effect.map(Array.map(({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }: SqlConnection.Row) => ({ row, rank, highlight }))))
                : Effect.sync(Array.empty),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { tableStatements };
