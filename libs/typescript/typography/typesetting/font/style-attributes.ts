import { StyleTag } from '@rasm/harfbuzz/types';
import { Array, Data, Equivalence, Number, Option, Order, Record, Result, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class StyleAttributes extends Data.Class<{
    readonly values: readonly { readonly axes: Record.ReadonlyRecord<string, Record.ReadonlyRecord<'min' | 'nominal' | 'max', number> & { readonly linked: Option.Option<number> }>; readonly name: string; readonly ordering: number; readonly elidable: boolean; readonly olderSibling: boolean }[];
    readonly fallback: Option.Option<string>;
}> {
    readonly same = Equivalence.mapInput(Equivalence.Number, (value: number) => Math.round(value * 2 ** 16));

    name(coordinateOf: (axis: string) => number): Option.Option<string> {
        const currentValues = this.values.filter(({ olderSibling }) => !olderSibling);
        const holding = currentValues.filter(({ axes }) => Record.every(axes, ({ min, max }, axis) => Number.between(coordinateOf(axis), { minimum: min, maximum: max }) || this.same(min, coordinateOf(axis)) || this.same(max, coordinateOf(axis))));
        const [combined, single] = Array.partition(holding, (value) => (Record.size(value.axes) > 1 ? Result.succeed(value) : Result.fail(value)));
        const [covered, combinations] = Array.mapAccum(
            Array.sortWith(combined, ({ axes }) => Record.size(axes), Order.flip(Order.Number)),
            new Set<string>(),
            (coveredAxes, value) => {
                const axes = new Set(Record.keys(value.axes));
                return coveredAxes.isDisjointFrom(axes) ? [coveredAxes.union(axes), [value]] : [coveredAxes, []];
            },
        );
        const candidates = Array.groupBy(
            single.flatMap((value) => Record.collect(value.axes, (axis, span) => ({ axis, span, value }))),
            Struct.get('axis'),
        );
        const selected = [
            ...combinations.flat(),
            ...Record.collect(
                Record.filter(candidates, (_, axis) => !covered.has(axis)),
                (axis, axisCandidates) =>
                    Array.min(
                        axisCandidates,
                        Order.mapInput(
                            Order.Tuple([Order.Boolean, Order.Boolean, Order.flip(Order.Number)]),
                            ({ span }: (typeof axisCandidates)[number]) => [span.min < span.max && axisCandidates.some((other) => other.span.min <= span.min && span.max <= other.span.max && other.span.max - other.span.min > span.max - span.min), !this.same(span.nominal, coordinateOf(axis)), span.max] as const,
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
        const complete = currentValues.length > 0 && currentValues.every(({ axes }) => Record.keys(axes).every((axis) => covered.has(axis) || Record.has(candidates, axis)));
        const name = labels.length > 0 ? Option.some(labels.join(' ')) : elided;
        return complete ? name : Option.none();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { StyleAttributes };
