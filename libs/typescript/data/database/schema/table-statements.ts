import { Array, Effect, Formatter, Option, Predicate, type Record, Result, Stream, String, Struct } from 'effect';
import { type SqlClient, type SqlConnection, Statement } from 'effect/sql';
import { Database } from '#/database';
import type { Column } from '#/schema/column';
import type { TableDefinition } from '#/schema/table-definition';
import { SqlDialect } from '#/sql-dialect';

// --- [VALUES] --------------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;
const comparisons = { gt: '>', gte: '>=', lt: '<', lte: '<=' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Scalar = string | number;
type Comparison = Partial<Record.ReadonlyRecord<keyof typeof comparisons, Scalar>> & { readonly not?: string; readonly between?: readonly [Scalar, Scalar] };
type Conditions = Record.ReadonlyRecord<string, string | Comparison | undefined>;
interface Selection {
    readonly where: Conditions;
    readonly order?: readonly (string | { readonly descending: string })[] | undefined;
    readonly limit?: number | undefined;
    readonly offset?: number | undefined;
    readonly per?: string | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const WritableDialect = SqlDialect.withCapabilities<'writes'>();
const tableStatements = (definition: TableDefinition, sql: SqlClient.SqlClient, rows: SqlDialect['Service']['rows']) => {
    const { name, key, columns } = definition;
    const table = sql`${sql(name)}`;
    const prefix = sql`${table}.`;
    const unscoped = sql.literal('');
    const inList = (names: readonly string[], scope = unscoped) => sql.csv(names.map((column) => sql`${scope}${sql(column)}`));
    const keys = (scope?: Statement.Fragment) => inList(key, scope);
    const projection = (scope = unscoped) => sql.csv(columns.map((column) => rows.read(column, scope)));
    const keyColumns = Array.getSomes(key.map((part) => definition.column(part)));
    const proposedKey = sql.csv(keyColumns.map(rows.extractField));
    const [writable, computed] = Array.partition(columns, (column) => (Option.isNone(column.generated) ? Result.succeed(column) : Result.fail(column)));
    const into = sql`INSERT INTO ${table} (${inList(writable.map(Struct.get('name')))}) SELECT ${sql.csv(writable.map(rows.extractField))} FROM`;
    const insertInto = (body: string, ...clauses: readonly Statement.Fragment[]) => sql`${sql.join(' ', false)([into, rows.rowSource(body), sql`ORDER BY ${proposedKey}`, ...clauses])}`;
    const among = (body: string) => sql`(${keys()}) IN (SELECT ${proposedKey} FROM ${rows.rowSource(body)})`;
    const find = (body: string) => sql`SELECT ${projection()} FROM ${table} WHERE ${among(body)} ORDER BY ${keys(prefix)}`;
    const context = { sql, name, table, prefix, aliases, keys, projection, returnedKey: sql.csv(keyColumns.map((column) => rows.read(column, unscoped))), onConflict: (action: string | Statement.Fragment) => sql.join(' ', false)([sql`ON CONFLICT (${keys()})`, action]), insertInto, find };
    const ranked = (column: Column, operand: Statement.Fragment) => rows.ranked?.(column, operand) ?? operand;
    const matching = (rules: Conditions) =>
        sql.and(
            columns.flatMap((column) => {
                const subject = sql`${prefix}${sql(column.name)}`;
                const castScalar = (scalar: Scalar) => ranked(column, rows.castText(column, sql`${`${scalar}`}`));
                const member = (body: string) => {
                    const source = rows.valueSource(body);
                    return sql.or([sql`${subject} IN (SELECT ${rows.castText(column, sql.literal('e.value'))} FROM ${source})`, ...(column.nullable ? [sql`(${subject} IS NULL AND EXISTS (SELECT 1 FROM ${source} WHERE e.value IS NULL))`] : [])]);
                };
                const compared = ({ not, between, ...range }: Comparison) => [
                    ...Array.fromNullishOr(not).map((body) => sql`NOT coalesce(${member(body)}, false)`),
                    ...Array.fromNullishOr(between).map(([low, high]) => sql`${ranked(column, subject)} BETWEEN ${castScalar(low)} AND ${castScalar(high)}`),
                    ...Struct.keys(comparisons).flatMap((comparison) => Array.fromNullishOr(range[comparison]).map((scalar) => sql`${ranked(column, subject)} ${sql.literal(comparisons[comparison])} ${castScalar(scalar)}`)),
                ];
                return Array.fromNullishOr(rules[column.name]).flatMap((rule) => (Predicate.isString(rule) ? [member(rule)] : compared(rule)));
            }),
        );
    const select = ({ where, order = [], limit, offset = 0, per }: Selection) => {
        const ordering = (scope: Statement.Fragment) => {
            const by = (part: string, direction = unscoped) => {
                const operand = sql`${scope}${sql(part)}`;
                return Option.match(definition.column(part), { onNone: () => sql`${operand}${direction}`, onSome: (column) => sql`${ranked(column, operand)}${direction}${column.nullable ? sql.literal(' NULLS LAST') : unscoped}` });
            };
            return sql.csv([...order, ...key].map((entry) => (Predicate.isString(entry) ? by(entry) : by(entry.descending, sql.literal(' DESC')))));
        };
        const count = limit ?? Number.MAX_SAFE_INTEGER;
        const paging = limit === undefined && offset === 0 ? unscoped : sql` LIMIT ${count} OFFSET ${offset}`;
        const inner = inList(columns.map(Struct.get('name')), prefix);
        const outer = sql.literal('t.');
        const position = sql('#position');
        return per === undefined
            ? sql`SELECT ${projection()} FROM ${table} WHERE ${matching(where)} ORDER BY ${ordering(prefix)}${paging}`
            : sql`SELECT ${projection(outer)} FROM (SELECT ${inner}, ROW_NUMBER() OVER (PARTITION BY ${prefix}${sql(per)} ORDER BY ${ordering(prefix)}) AS ${position} FROM ${table} WHERE ${matching(where)}) t WHERE t.${position} > ${offset} AND t.${position} <= ${offset + count} ORDER BY ${outer}${sql(per)}, ${ordering(outer)}`;
    };
    const insertion = (proposedRows: readonly SqlConnection.Row[]) => insertInto(Formatter.formatJson(proposedRows), ...(rows.append === undefined ? [sql`RETURNING ${projection()}`] : []));
    const remove = (filter: Statement.Fragment) => sql`DELETE FROM ${table} WHERE ${filter} RETURNING ${projection()}`;
    const writing = (statement: Statement.Statement<SqlConnection.Row>) => SqlDialect.use(({ writes }) => (writes === undefined ? Effect.void : Effect.asVoid(statement)));
    return {
        find,
        select,
        stream: (selection: Selection) => (rows.streaming ? select(selection).stream : Stream.fromIterableEffect(select(selection))),
        count: (where: Conditions) => sql`SELECT COUNT(*) AS ${sql('count')} FROM ${table} WHERE ${matching(where)}`,
        exists: (where: Conditions) => sql`SELECT 1 AS ${sql('present')} FROM ${table} WHERE ${matching(where)} LIMIT 1`,
        insertion,
        insert: (proposedRows: readonly SqlConnection.Row[]) =>
            rows.append === undefined
                ? insertion(proposedRows)
                : rows.append(insertion(proposedRows), proposedRows, writable).pipe(
                      Effect.filterOrElse(
                          () => Array.isReadonlyArrayEmpty(computed),
                          () => find(Formatter.formatJson(proposedRows)),
                      ),
                  ),
        upsert: (body: string, updated: readonly string[]) => WritableDialect.use(({ writes }) => Database.atomic(writes.upsert(context, body, updated))).pipe(Effect.map(Array.flatMap(Array.map(({ [aliases.inserted.value]: inserted, ...returnedKey }: SqlConnection.Row) => ({ key: returnedKey, inserted }))))),
        ensure: (body: string) => WritableDialect.use(({ writes }) => Database.atomic(writes.ensure(context, body))).pipe(Effect.map(Array.lastNonEmpty)),
        update: (where: Conditions, patch: Record.ReadonlyRecord<string, Scalar | null | undefined>) =>
            sql`UPDATE ${table} SET ${sql.csv(
                writable.flatMap((column) => {
                    const value = patch[column.name];
                    return value === undefined ? [] : [sql`${sql(column.name)} = ${value === null ? sql.literal('NULL') : rows.castText(column, sql`${`${value}`}`)}`];
                }),
            )} WHERE ${matching(where)} RETURNING ${projection()}`,
        delete: (where: Conditions) => remove(matching(where)),
        deleteUnreadable: (body: string) => writing(remove(among(body))),
        replace: (names: readonly string[], previousColumn: (name: string) => string, body: string) => {
            const documents = Array.getSomes(names.map((column) => definition.column(column)));
            const assigned = documents.map((column) => sql`${sql(column.name)} = ${rows.extractField(column)}`);
            const unchanged = documents.map((column) => sql`${prefix}${sql(column.name)} IS NOT DISTINCT FROM ${rows.extractField({ ...column, name: previousColumn(column.name) })}`);
            return writing(sql`UPDATE ${table} SET ${sql.csv(assigned)} FROM ${rows.rowSource(body)} WHERE ${sql.and([sql`(${keys(prefix)}) = (${proposedKey})`, ...unchanged])}`);
        },
        search: ({ text, limit, where = {}, marks }: { readonly text: string; readonly limit: number; readonly where?: Conditions; readonly marks?: { readonly open: string; readonly close: string } }) =>
            String.hasNonWhitespace(text)
                ? Effect.flatMap(Effect.all([SqlDialect.withCapabilities<'search'>(), Effect.orDie(Effect.fromOption(definition.fulltext))]), ([{ search }, fulltext]) =>
                      search(context, { fulltext, text, pattern: `%${text.replaceAll(/[%\\_]/gv, globalThis.String.raw`\$&`)}%`, marks: Option.fromUndefinedOr(marks), limit, filter: matching(where) }),
                  ).pipe(Effect.map(Array.map(({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }: SqlConnection.Row) => ({ row, rank, highlight }))))
                : Effect.succeed([]),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { tableStatements };
