import { Format } from '@rasm/format/format';
import { Array, Data, Formatter, Match, Number, Option, Predicate, Record, Result, Schema, SchemaGetter, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class ToolCall extends Data.Class<{ readonly tool: string; readonly arguments: Schema.JsonObject }> {
    format(): string {
        return `${this.tool} ${Formatter.formatJson(this.arguments)}`;
    }
}

class Report extends Data.Class<{
    readonly rows: readonly {
        readonly head: readonly string[];
        readonly value?: string;
        readonly facts?: readonly string[];
        readonly call?: ToolCall | undefined;
        readonly rows?: Report['rows'];
        readonly more?: (after: Option.Option<string>) => ToolCall;
        readonly pinned?: boolean;
        readonly cut?: number;
    }[];
    readonly next?: ToolCall;
    readonly budget?: number;
}> {
    static readonly page = 6000;
    static readonly format = new Format({ locales: 'en', numberFormat: { useGrouping: false }, listFormat: { style: 'narrow' }, durationFormat: { style: 'narrow' } });
    static readonly quoted = (text: string) => (/^\s|\s$|, |: |["\n]/u.test(text) ? Formatter.formatJson(text) : text);
    static readonly of = (value: unknown): Report => new Report({ rows: describe(value, Option.none()) });
    static readonly schema: Schema.Codec<Report, string> = Schema.String.pipe(Schema.decodeTo(Schema.instanceOf(Report), { decode: SchemaGetter.forbidden(() => 'report text is encode-only'), encode: SchemaGetter.transform((report) => report.render()) }));

    static toolCall<Parameters extends Schema.ConstraintEncoder<Schema.JsonObject, unknown>>(tool: { readonly name: string; readonly parametersSchema?: Parameters }, args: Parameters['Encoded']): ToolCall {
        return new ToolCall({ tool: tool.name, arguments: args });
    }

    render(): string {
        const budget = this.budget ?? Report.page;
        const cuts = (rows: Report['rows']): readonly number[] => rows.flatMap((row) => [...Array.fromNullishOr(row.cut), ...cuts(row.rows ?? [])]);
        const levels = Array.prepend(Array.sort(Array.dedupe(cuts(this.rows)), Number.Order).map(Number.increment), 0);
        const fitted = Array.findFirst(levels, (level) => Option.liftPredicate(fit(this, { level, budget: Infinity }), ({ used }) => used <= budget)).pipe(Option.getOrElse(() => fit(this, { level: Array.lastNonEmpty(levels), budget })));
        return [...fitted.lines, ...Array.fromNullishOr(this.next).map((call) => formatRow({ head: ['next'], value: call.format() }))].join('\n');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatRow = ({ head, value, facts = [], call }: Report['rows'][number]) => Record.toEntries({ ': ': Array.fromNullishOr(value), ', ': facts, ' - ': Array.fromNullishOr(call?.format()) }).reduce((line, [separator, parts]) => [line, ...parts].filter(String.isNonEmpty).join(separator), head.join(' '));
const describe = (value: unknown, label: Option.Option<string>): Report['rows'] => {
    const head = Option.toArray(label);
    const under = (rows: Report['rows']): Report['rows'] =>
        rows.every((row) => Array.isReadonlyArrayEmpty(row.head) && row.rows === undefined)
            ? [rows.flatMap((row) => Array.fromNullishOr(row.value))].filter(Array.isReadonlyArrayNonEmpty).map((values) => ({ head, value: Report.format.list(values.map(Report.quoted)) }))
            : Option.match(label, { onNone: () => rows, onSome: (name) => [{ head: [`${name}:`], rows }] });
    return Match.value(value).pipe(
        Match.when(true, () => [{ head }]),
        Match.when(0, () => []),
        Match.when(Match.number, (amount) => [{ head, value: Report.format.number(amount) }]),
        Match.when(Match.string, (text) => {
            const lines = text.split('\n').filter(String.isNonEmpty);
            return Predicate.isTupleOf(lines, 1) ? [{ head, value: lines[0] }] : under(lines.map((line) => ({ head: [line] })));
        }),
        Match.when(
            (held: unknown): held is readonly unknown[] => Array.isArray(held),
            (items) =>
                under(
                    items.flatMap((item) => {
                        const rows = describe(item, Option.none());
                        const [flat, nested] = Array.partition(rows, (row) => (row.rows === undefined ? Result.succeed([...row.head, ...Array.fromNullishOr(row.value).map(Report.quoted)]) : Result.fail(row)));
                        return Predicate.isObject(item) ? Array.matchLeft(flat, { onEmpty: () => nested, onNonEmpty: (first, rest) => [{ head: first, facts: rest.map(Array.join(' ')), rows: nested }] }) : rows;
                    }),
                ),
        ),
        Match.when(Predicate.isObject, (held) => under(Record.collect(held, (key, each) => describe(each, Option.some(String.noCase()(key)))).flat())),
        Match.orElse(() => []),
    );
};
const measure = (lines: readonly string[]) => Number.sumAll(lines.map((line) => line.length + 1));
const fit = (parent: Pick<Report['rows'][number], 'rows' | 'more'>, { level, budget, depth = 0, used = 0 }: { readonly level: number; readonly budget: number; readonly depth?: number; readonly used?: number }): { readonly lines: readonly string[]; readonly used: number } => {
    const rows = parent.rows ?? [];
    const indent = '  '.repeat(depth);
    const pinned = rows.findLastIndex((row) => row.pinned === true) + 1;
    const wanted = Math.max(pinned, Array.takeWhile(rows, (row) => (row.cut ?? Infinity) >= level).length);
    const groups = Array.chop(rows, (rest) => {
        const [loose, tail] = Array.span(rest, (row) => Array.isReadonlyArrayEmpty(row.head));
        return [[...loose, ...Array.take(tail, 1)].map((row) => ({ row, own: [formatRow(row)].filter(String.isNonEmpty).map((text) => `${indent}${text.replaceAll('\n', `\n${indent}  `)}`) })), Array.drop(tail, 1)] as const;
    });
    const [placed, chunks] = Array.mapAccum(groups, { count: 0, used, open: true }, (state, group) => {
        const taken = state.open && state.count + group.length <= wanted && (state.count === 0 || state.used + measure(group.flatMap(({ own }) => own)) <= budget * (state.count < pinned ? 2 : 1)) ? group : [];
        const [spent, lines] = Array.mapAccum(taken, state.used, (total, { row, own }) => {
            const inner = fit(row, { level, budget, depth: depth + own.length, used: total + measure(own) });
            return [inner.used, [...own, ...inner.lines]] as const;
        });
        return [{ count: state.count + taken.length, used: spent, open: Array.isReadonlyArrayNonEmpty(taken) }, lines.flat()] as const;
    });
    const more = [rows.length - placed.count].filter((left) => left > 0).map((left) => `${indent}${formatRow({ head: ['more'], value: Report.format.number(left), call: parent.more?.(Option.flatMap(Array.get(rows, placed.count - 1), (row) => Array.head(row.head))) })}`);
    return { lines: [...chunks.flat(), ...more], used: placed.used + measure(more) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Report };
