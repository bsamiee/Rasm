import { Array, Data, Equivalence, Number, Option, Order, Record, Result, Struct } from 'effect';
import { StyleTag } from 'harfbuzzjs/engine/types';

// --- [TYPES] ---------------------------------------------------------------------------

class StyleAttributes extends Data.Class<{
    readonly values: readonly { readonly axes: Record.ReadonlyRecord<string, Record.ReadonlyRecord<'min' | 'nominal' | 'max', number> & { readonly linked: Option.Option<number> }>; readonly name: string; readonly ordering: number; readonly elidable: boolean; readonly olderSibling: boolean }[];
    readonly fallback: Option.Option<string>;
}> {
    readonly same = Equivalence.mapInput(Equivalence.Number, (value: number) => Math.round(value * 2 ** 16));

    name(at: (axis: string) => number): Option.Option<string> {
        const stated = this.values.filter(({ olderSibling }) => !olderSibling);
        const holding = stated.filter(({ axes }) => Record.every(axes, ({ min, max }, axis) => Number.between(at(axis), { minimum: min, maximum: max }) || this.same(min, at(axis)) || this.same(max, at(axis))));
        const [combined, single] = Array.partition(holding, (value) => (Record.size(value.axes) > 1 ? Result.succeed(value) : Result.fail(value)));
        const [covered, chosen] = Array.mapAccum(
            Array.sortWith(combined, ({ axes }) => Record.size(axes), Order.flip(Order.Number)),
            new Set<string>(),
            (taken, value) => {
                const axes = new Set(Record.keys(value.axes));
                return taken.isDisjointFrom(axes) ? [taken.union(axes), [value]] : [taken, []];
            },
        );
        const candidates = Array.groupBy(
            single.flatMap((value) => Record.collect(value.axes, (axis, span) => ({ axis, span, value }))),
            Struct.get('axis'),
        );
        const selected = [
            ...chosen.flat(),
            ...Record.collect(
                Record.filter(candidates, (_, axis) => !covered.has(axis)),
                (axis, held) =>
                    Array.min(
                        held,
                        Order.mapInput(
                            Order.Tuple([Order.Boolean, Order.Boolean, Order.flip(Order.Number)]),
                            ({ span }: (typeof held)[number]) => [span.min < span.max && held.some((other) => other.span.min <= span.min && span.max <= other.span.max && other.span.max - other.span.min > span.max - span.min), !this.same(span.nominal, at(axis)), span.max] as const,
                        ),
                    ).value,
            ),
        ];
        const labels = Array.sortWith(
            selected.filter(({ elidable }) => !elidable),
            Struct.get('ordering'),
            Order.Number,
        ).map(Struct.get('name'));
        const elided = Option.orElse(this.fallback, () =>
            Option.map(
                Array.findFirst(selected, ({ axes }) => Record.has(axes, StyleTag.WEIGHT)),
                Struct.get('name'),
            ),
        );
        const complete = stated.length > 0 && stated.every(({ axes }) => Record.keys(axes).every((axis) => covered.has(axis) || Record.has(candidates, axis)));
        const named = labels.length > 0 ? Option.some(labels.join(' ')) : elided;
        return complete ? named : Option.none();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { StyleAttributes };
