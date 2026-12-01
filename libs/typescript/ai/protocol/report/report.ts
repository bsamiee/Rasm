import { Format } from '@rasm/format';
import { Array, Data, Match, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INDENT = '  ';
const BUDGET = { page: 6000, pinned: 2 } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Call extends Data.Class<{ readonly tool: string; readonly given: Schema.JsonObject }> {
    static readonly of = <Parameters extends Schema.ConstraintEncoder<Schema.JsonObject, unknown>>({ name }: { readonly name: string; readonly parametersSchema: Parameters }, given: Parameters['Encoded']) => new Call({ tool: name, given });
    static readonly text = ({ tool, given }: Call): string => `${tool} ${argument(given)}`;
}
class Row extends Data.Class<{
    readonly head: readonly string[];
    readonly value?: string;
    readonly facts?: readonly string[];
    readonly call?: Call;
    readonly rows?: readonly Row[];
    readonly more?: (after: Option.Option<string>) => Call;
    readonly pinned?: boolean;
    readonly cut?: number;
}> {}
class Report extends Data.Class<{ readonly rows: readonly Row[]; readonly next?: Call; readonly budget?: number }> {
    static readonly page: number = BUDGET.page;
    static readonly format = new Format({ locales: 'en', useGrouping: false, listType: 'unit', durationStyle: 'narrow' });
    static readonly of = (value: unknown): Report => new Report({ rows: describe(value, Option.none()) });
    static readonly text = (report: Report): string => [...fit(report.rows, report.budget ?? BUDGET.page), ...Array.fromNullishOr(report.next).map((call) => writeLine(new Row({ head: ['next'], value: Call.text(call) })))].join('\n');
    static readonly schema: Schema.Codec<Report, string> = Schema.String.pipe(Schema.decodeTo(Schema.instanceOf(Report), { decode: SchemaGetter.forbidden(() => 'report text decodes to no report'), encode: SchemaGetter.transform(Report.text) }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const argument = (value: unknown): string =>
    Match.value(value).pipe(
        Match.when(Predicate.isObjectOrArray, (held) => (Array.isArray(held) ? `[${held.map(argument).join(',')}]` : `{${Record.collect(held, (key, each) => `${key}:${argument(each)}`).join(', ')}}`)),
        Match.orElse((scalar) => JSON.stringify(scalar)),
    );
const writeLine = ({ head, value, facts = [], call }: Row) => {
    const heading = [head.join(' '), ...Array.fromNullishOr(value)].filter(String.isNonEmpty).join(': ');
    const line = [heading, ...facts].filter(String.isNonEmpty).join(', ');
    return call === undefined ? line : `${line} - ${Call.text(call)}`;
};
const describe = (value: unknown, label: Option.Option<string>): readonly Row[] => {
    const head = Option.toArray(label);
    const under = (rows: readonly Row[]) => (Array.isReadonlyArrayEmpty(rows) ? [] : Option.match(label, { onNone: () => rows, onSome: (name) => [new Row({ head: [`${name}:`], rows })] }));
    return Match.value(value).pipe(
        Match.when(true, () => [new Row({ head })]),
        Match.when(Match.number, (amount) => (amount === 0 ? [] : [new Row({ head, value: Report.format.count(amount) })])),
        Match.when(Match.string, (text) => {
            const lines = text.split('\n').filter(String.isNonEmpty);
            return Predicate.isTupleOf(lines, 1) ? [new Row({ head, value: lines[0] })] : under(lines.map((line) => new Row({ head: [line] })));
        }),
        Match.when(Predicate.isObjectOrArray, (held) => {
            const rows = Array.isArray(held) ? held.flatMap((item) => (Predicate.isObject(item) ? row(item) : describe(item, Option.none()))) : Record.collect(held, (key, each) => describe(each, Option.some(String.noCase()(key)))).flat();
            const values = rows.flatMap(({ value: text }) => Array.fromNullishOr(text));
            return Array.isArray(held) && rows.every((each) => Array.isReadonlyArrayEmpty(each.head) && each.rows === undefined) ? Array.match(values, { onEmpty: Array.empty, onNonEmpty: (texts) => [new Row({ head, value: Report.format.list(texts.map(Format.quoted)) })] }) : under(rows);
        }),
        Match.orElse((): readonly Row[] => []),
    );
};
const row = (item: unknown): readonly Row[] => {
    const [flat, nested] = Array.partition(describe(item, Option.none()), (each) => (each.rows === undefined ? Result.succeed(each) : Result.fail(each)));
    const named = flat.map(({ head, value }) => [...head, ...Array.fromNullishOr(value).map(Format.quoted)]);
    return Array.match(named, {
        onEmpty: () => nested,
        onNonEmpty: (parts) => [new Row({ head: Array.headNonEmpty(parts), facts: Array.tailNonEmpty(parts).map((part) => part.join(' ')), ...(Array.isReadonlyArrayEmpty(nested) ? {} : { rows: nested }) })],
    });
};
const orders = (rows: readonly Row[]): readonly number[] => rows.flatMap((each) => [...Array.fromNullishOr(each.cut), ...orders(each.rows ?? [])]);
const layout = (rows: readonly Row[], level: number) => {
    const groups = Array.chop(rows, (rest) => {
        const [loose, tail] = Array.span(rest, ({ head }) => Array.isReadonlyArrayEmpty(head));
        return [[...loose, ...Array.take(tail, 1)], Array.drop(tail, 1)] as const;
    });
    const pinned =
        Option.getOrElse(
            Array.findLastIndex(rows, (each) => each.pinned === true),
            () => -1,
        ) + 1;
    const cut = Option.getOrElse(
        Array.findFirstIndex(rows, (each) => each.cut !== undefined && each.cut < level),
        () => rows.length,
    );
    return { groups, pinned, wanted: Math.max(cut, pinned) };
};
const print =
    (rows: readonly Row[], depth: number, level: number, budget: number, more: Option.Option<NonNullable<Row['more']>>) =>
    (used: number): { readonly lines: readonly string[]; readonly used: number } => {
        const indent = INDENT.repeat(depth);
        const { groups, pinned, wanted } = layout(rows, level);
        const [state, chunks] = Array.mapAccum(groups, { start: 0, used, cut: Option.none<number>() }, (spent, group) => {
            const drawn = group.map((each) => ({ each, own: [writeLine(each)].filter(String.isNonEmpty).map((text) => `${indent}${text.replaceAll('\n', `\n${indent}${INDENT}`)}`) }));
            const cost = Number.sumAll(drawn.flatMap(({ own }) => own.map((text) => text.length + 1)));
            const fits = Option.isNone(spent.cut) && spent.start + group.length <= wanted && (spent.start === 0 || spent.used + cost <= budget || (spent.start < pinned && spent.used + cost <= budget * BUDGET.pinned));
            const [total, lines] = Array.mapAccum(fits ? drawn : [], spent.used, (sum, { each, own }) => {
                const inner = print(each.rows ?? [], depth + own.length, level, budget, Option.fromUndefinedOr(each.more))(sum + Number.sumAll(own.map((text) => text.length + 1)));
                return [inner.used, [...own, ...inner.lines]] as const;
            });
            return [{ start: spent.start + group.length, used: total, cut: fits ? spent.cut : Option.orElse(spent.cut, () => Option.some(spent.start)) }, lines.flat()] as const;
        });
        const left = Option.map(state.cut, (at) => {
            const cursor = Option.flatMap(Array.get(rows, at - 1), ({ head }) => Array.head(head));
            return `${indent}${writeLine(new Row({ head: ['more'], value: Report.format.count(rows.length - at), ...Option.getOrUndefined(Option.map(more, (resume) => ({ call: resume(cursor) }))) }))}`;
        });
        return { lines: [...chunks.flat(), ...Option.toArray(left)], used: state.used + Option.match(left, { onNone: () => 0, onSome: (line) => line.length + 1 }) };
    };
const fit = (rows: readonly Row[], budget: number) => {
    const levels = Array.prepend(Array.sort(Array.dedupe(orders(rows)), Order.Number).map(Number.increment), 0);
    return Option.getOrElse(
        Array.findFirst(levels, (level) => Option.liftPredicate(print(rows, 0, level, globalThis.Number.POSITIVE_INFINITY, Option.none())(0), ({ used }) => used <= budget)),
        () => print(rows, 0, Array.lastNonEmpty(levels), budget, Option.none())(0),
    ).lines;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Call, Report, Row };
