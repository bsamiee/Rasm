import { Array, Number, Option, Order, pipe, Record, Schema, Struct } from 'effect';
import { calculateClamp, calculateTypeScale, type UtopiaTypeConfig } from 'utopia-core';

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Range = Schema.Struct(Struct.Record(['min', 'max'], Positive));
const ascending = Schema.makeFilter((points: readonly { readonly size: number }[]) => Array.window(points, 2).every(([below, above]) => below.size < above.size), { expected: 'point sizes in ascending order' });
class TypeScale extends Schema.Class<TypeScale, { readonly brand: unique symbol }>('TypeScale')({
    width: Range.check(Schema.makeFilter(({ min, max }) => min < max, { expected: 'min < max' })),
    size: Range,
    ratio: Range,
    range: Schema.Struct(Struct.Record(['negative', 'positive'], Schema.Natural)),
    relativeTo: Schema.Literals(['viewport', 'container', 'viewport-width'] as const satisfies readonly NonNullable<UtopiaTypeConfig['relativeTo']>[]),
    leading: Schema.NonEmptyArray(Schema.Struct({ size: Positive, ratio: Positive })).check(ascending),
    tracking: Schema.NonEmptyArray(Schema.Struct({ size: Positive, em: Schema.Finite })).check(ascending),
}) {
    steps() {
        const { width, size, ratio, range, relativeTo } = this;
        return pipe(
            calculateTypeScale({ minWidth: width.min, maxWidth: width.max, minFontSize: size.min, maxFontSize: size.max, minTypeScale: ratio.min, maxTypeScale: ratio.max, negativeSteps: range.negative, positiveSteps: range.positive, relativeTo }),
            Array.sortWith(Struct.get('step'), Order.Number),
            Array.map(({ step, minFontSize, maxFontSize, clamp, wcagViolation }) => {
                const sizes = { min: minFontSize, max: maxFontSize };
                return { step, size: sizes, clamp, leading: this.#fluid(this.leading, Struct.get('ratio'), sizes), tracking: this.#fluid(this.tracking, Struct.get('em'), sizes), violation: Option.fromNullishOr(wcagViolation) };
            }),
        );
    }

    #fluid<P extends { readonly size: number }>(points: Array.NonEmptyReadonlyArray<P>, value: (point: P) => number, sizes: { readonly min: number; readonly max: number }) {
        const ends = Record.map(sizes, (size) => {
            const held = Number.clamp(size, { minimum: Array.headNonEmpty(points).size, maximum: Array.lastNonEmpty(points).size });
            return Option.match(
                Array.findFirst(Array.window(points, 2), ([, above]) => held <= above.size),
                { onNone: () => value(Array.headNonEmpty(points)), onSome: ([below, above]) => value(below) + ((value(above) - value(below)) * (held - below.size)) / (above.size - below.size) },
            );
        });
        return { ...ends, clamp: calculateClamp({ minSize: ends.min * sizes.min, maxSize: ends.max * sizes.max, minWidth: this.width.min, maxWidth: this.width.max, relativeTo: this.relativeTo }) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypeScale };
