import { Format } from '@rasm/format/format';
import { Array, Data, Match, Number, Option, Predicate, Record, Result, Schema, SchemaGetter, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Row {
    readonly head: readonly string[];
    readonly value?: string;
    readonly facts?: readonly string[];
    readonly call?: ToolCall;
    readonly rows?: readonly Row[];
    readonly more?: (after: Option.Option<string>) => ToolCall;
    readonly pinned?: boolean;
    readonly cut?: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const INDENT = '  ';
const AMBIGUOUS = /^\s|\s$|, |: |["\n]/u;
const BUDGET = { page: 6000, pinned: 2 } as const;

// --- [MODELS] --------------------------------------------------------------------------

class ToolCall extends Data.Class<{ readonly tool: string; readonly arguments: Schema.JsonObject }> {
    format(): string {
        return `${this.tool} ${formatArgument(this.arguments)}`;
    }
}
class Report extends Data.Class<{ readonly rows: readonly Row[]; readonly next?: ToolCall; readonly budget?: number }> {
    static readonly page: number = BUDGET.page;
    static readonly format = new Format({ locales: 'en', useGrouping: false, listType: 'unit', durationStyle: 'narrow' });
    static readonly quoted = (text: string) => (AMBIGUOUS.test(text) ? `"${text}"` : text);
    static readonly of = (value: unknown): Report => new Report({ rows: describe(value, Option.none()) });
    static readonly schema: Schema.Codec<Report, string> = Schema.String.pipe(Schema.decodeTo(Schema.instanceOf(Report), { decode: SchemaGetter.forbidden(() => 'report text is encode-only'), encode: SchemaGetter.transform((report) => report.render()) }));

    static toolCall<Parameters extends Schema.ConstraintEncoder<Schema.JsonObject, unknown>>(tool: { readonly name: string; readonly parametersSchema: Parameters }, args: Parameters['Encoded']): ToolCall;
    static toolCall(tool: string, args: Schema.JsonObject): ToolCall;
    static toolCall(tool: string | { readonly name: string }, args: Schema.JsonObject): ToolCall {
        return new ToolCall({ tool: Predicate.isString(tool) ? tool : tool.name, arguments: args });
    }

    render(): string {
        const budget = this.budget ?? BUDGET.page;
        const levels = Array.prepend(Array.sort(Array.dedupe(cutLevels(this.rows)), Number.Order).map(Number.increment), 0);
        const fitted = Option.getOrElse(
            Array.findFirst(levels, (level) => Option.liftPredicate(renderRows(this.rows, 0, level, globalThis.Number.POSITIVE_INFINITY, undefined, 0), ({ used }) => used <= budget)),
            () => renderRows(this.rows, 0, Array.lastNonEmpty(levels), budget, undefined, 0),
        ).lines;
        return [...fitted, ...Array.fromNullishOr(this.next).map((call) => formatRow({ head: ['next'], value: call.format() }))].join('\n');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isArray = (item: unknown): item is readonly unknown[] => Array.isArray(item);
const formatArgument = (value: unknown): string =>
    Match.value(value).pipe(
        Match.when(isArray, (items) => `[${items.map(formatArgument).join(',')}]`),
        Match.when(Predicate.isObject, (held) => `{${Record.collect(Record.filter(held, Predicate.isNotUndefined), (key, each) => `${key}:${formatArgument(each)}`).join(', ')}}`),
        Match.when(Match.undefined, () => 'null'),
        Match.orElse((scalar) => JSON.stringify(scalar)),
    );
const formatRow = ({ head, value, facts = [], call }: Row) => {
    const heading = [head.join(' '), ...Array.fromNullishOr(value)].filter(String.isNonEmpty).join(': ');
    const line = [heading, ...facts].filter(String.isNonEmpty).join(', ');
    return call === undefined ? line : `${line} - ${call.format()}`;
};
const describe = (value: unknown, label: Option.Option<string>): readonly Row[] => {
    const head = Option.toArray(label);
    const under = (rows: readonly Row[]) => (Array.isReadonlyArrayEmpty(rows) ? [] : Option.match(label, { onNone: () => rows, onSome: (name) => [{ head: [`${name}:`], rows }] }));
    return Match.value(value).pipe(
        Match.when(true, () => [{ head }]),
        Match.when(Match.number, (amount) => (amount === 0 ? [] : [{ head, value: Report.format.count(amount) }])),
        Match.when(Match.string, (text) => {
            const lines = text.split('\n').filter(String.isNonEmpty);
            return Predicate.isTupleOf(lines, 1) ? [{ head, value: lines[0] }] : under(lines.map((line) => ({ head: [line] })));
        }),
        Match.when(isArray, (items) => {
            const rows = items.flatMap((item) => (Predicate.isObject(item) ? describeObject(item) : describe(item, Option.none())));
            const values = rows.flatMap(({ value: text }) => Array.fromNullishOr(text));
            return rows.every((each) => Array.isReadonlyArrayEmpty(each.head) && each.rows === undefined) ? Array.match(values, { onEmpty: Array.empty, onNonEmpty: (texts) => [{ head, value: Report.format.list(texts.map(Report.quoted)) }] }) : under(rows);
        }),
        Match.when(Predicate.isObject, (held) => under(Record.collect(held, (key, each) => describe(each, Option.some(String.noCase()(key)))).flat())),
        Match.orElse((): readonly Row[] => []),
    );
};
const describeObject = (item: unknown): readonly Row[] => {
    const [flat, nested] = Array.partition(describe(item, Option.none()), (each) => (each.rows === undefined ? Result.succeed(each) : Result.fail(each)));
    const named = flat.map(({ head, value }) => [...head, ...Array.fromNullishOr(value).map(Report.quoted)]);
    return Array.match(named, {
        onEmpty: () => nested,
        onNonEmpty: (parts) => [{ head: Array.headNonEmpty(parts), facts: Array.tailNonEmpty(parts).map((part) => part.join(' ')), ...(Array.isReadonlyArrayEmpty(nested) ? {} : { rows: nested }) }],
    });
};
const cutLevels = (rows: readonly Row[]): readonly number[] => rows.flatMap((each) => [...Array.fromNullishOr(each.cut), ...cutLevels(each.rows ?? [])]);
const renderRows = (rows: readonly Row[], depth: number, level: number, budget: number, more: Row['more'], used: number): { readonly lines: readonly string[]; readonly used: number } => {
    const indent = INDENT.repeat(depth);
    const groups = Array.chop(rows, (rest) => {
        const [loose, tail] = Array.span(rest, ({ head }) => Array.isReadonlyArrayEmpty(head));
        return [[...loose, ...Array.take(tail, 1)], Array.drop(tail, 1)] as const;
    });
    const pinned = Option.match(
        Array.findLastIndex(rows, (each) => each.pinned === true),
        { onNone: () => 0, onSome: Number.increment },
    );
    const cut = Option.getOrElse(
        Array.findFirstIndex(rows, (each) => each.cut !== undefined && each.cut < level),
        () => rows.length,
    );
    const wanted = Math.max(cut, pinned);
    const measure = (each: Row) => {
        const text = formatRow(each);
        const line = text === '' ? undefined : `${indent}${text.replaceAll('\n', `\n${indent}${INDENT}`)}`;
        return { each, lines: line === undefined ? [] : [line], cost: line === undefined ? 0 : line.length + 1 };
    };
    const descend = (sum: number, { each, lines, cost }: ReturnType<typeof measure>) => {
        const inner = renderRows(each.rows ?? [], depth + lines.length, level, budget, each.more, sum + cost);
        return [inner.used, [...lines, ...inner.lines]] as const;
    };
    const [state, chunks] = Array.mapAccum(groups, { start: 0, used, cut: Option.none<number>() }, (spent, group) => {
        if (Option.isSome(spent.cut)) {
            return [spent, Array.empty<string>()] as const;
        }
        const drawn = group.map(measure);
        const cost = Number.sumAll(drawn.map(Struct.get('cost')));
        const fits = spent.start + group.length <= wanted && (spent.start === 0 || spent.used + cost <= budget || (spent.start < pinned && spent.used + cost <= budget * BUDGET.pinned));
        if (!fits) {
            return [{ ...spent, cut: Option.some(spent.start) }, Array.empty<string>()] as const;
        }
        const [total, lines] = Array.mapAccum(drawn, spent.used, descend);
        return [{ start: spent.start + group.length, used: total, cut: spent.cut }, lines.flat()] as const;
    });
    const left = Option.map(state.cut, (at) => {
        const cursor = Option.flatMap(Array.get(rows, at - 1), ({ head }) => Array.head(head));
        return `${indent}${formatRow({ head: ['more'], value: Report.format.count(rows.length - at), ...(more === undefined ? {} : { call: more(cursor) }) })}`;
    });
    return { lines: [...chunks.flat(), ...Option.toArray(left)], used: state.used + Option.match(left, { onNone: () => 0, onSome: (line) => line.length + 1 }) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Report };
