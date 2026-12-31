import { bisector } from 'd3-array';
import { Array, Number, Option, Record, Schema, Struct } from 'effect';
import { calculateClamp, calculateTypeScale, type UtopiaTypeConfig } from 'utopia-core';

// --- [VALUES] --------------------------------------------------------------------------

const sizesByPoint = bisector((point: { readonly size: number }) => point.size);

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Ratio = Schema.Finite.check(Schema.isGreaterThan(1));
const Range = Schema.Struct(Struct.Record(['min', 'max'], Positive));
const ascending = Schema.makeFilter((points: readonly { readonly size: number }[]) => Array.window(points, 2).every(([below, above]) => below.size < above.size), { expected: 'point sizes in ascending order' });

class TypeScale extends Schema.Class<TypeScale, { readonly brand: unique symbol }>('TypeScale')({
    progression: Schema.TaggedUnion({
        Static: { size: Positive, ratio: Ratio },
        Fluid: {
            width: Range.check(Schema.makeFilter(({ min, max }) => min < max, { expected: 'min < max' })),
            size: Range,
            ratio: Schema.Struct(Struct.Record(['min', 'max'], Ratio)),
            relativeTo: Schema.optionalKey(Schema.Literals(['viewport', 'container', 'viewport-width'] as const satisfies readonly NonNullable<UtopiaTypeConfig['relativeTo']>[])),
        },
    }),
    range: Schema.Struct(Struct.Record(['negative', 'positive'], Schema.Natural)),
    leading: Schema.NonEmptyArray(Schema.Struct({ size: Positive, ratio: Positive })).check(ascending),
    tracking: Schema.NonEmptyArray(Schema.Struct({ size: Positive, em: Schema.Finite })).check(ascending),
}) {
    steps() {
        const { progression, range, leading, tracking } = this;
        const { raw, format } = TypeScale.fields.progression.match(progression, {
            Static: ({ size, ratio }) => ({
                raw: Array.map(Array.range(-range.negative, range.positive), (step) => {
                    const fontSize = size * ratio ** step;
                    const rounded = Number.round(fontSize, 4) + 0;
                    return { step, minFontSize: rounded, maxFontSize: rounded, clamp: toRem(fontSize), wcagViolation: null };
                }),
                format: ({ min }: { readonly min: number }) => toRem(min),
            }),
            Fluid: (fluid) => {
                const viewport = { minWidth: fluid.width.min, maxWidth: fluid.width.max, ...Struct.pick(fluid, ['relativeTo']) };
                return {
                    raw: Array.sortWith(calculateTypeScale({ ...viewport, minFontSize: fluid.size.min, maxFontSize: fluid.size.max, minTypeScale: fluid.ratio.min, maxTypeScale: fluid.ratio.max, negativeSteps: range.negative, positiveSteps: range.positive }), Struct.get('step'), Number.Order),
                    format: ({ min, max }: { readonly min: number; readonly max: number }) => calculateClamp({ ...viewport, minSize: min, maxSize: max }),
                };
            },
        });
        return Array.map(raw, ({ step, minFontSize, maxFontSize, clamp, wcagViolation }) => {
            const sizes = { min: minFontSize, max: maxFontSize };
            const measure = <P extends { readonly size: number }>(points: Array.NonEmptyReadonlyArray<P>, value: (point: P) => number) => {
                const ends = Record.map(sizes, (size) => {
                    const next = sizesByPoint.right(points, size);
                    const below = points[next - 1] ?? Array.headNonEmpty(points);
                    const above = points[next] ?? below;
                    return below === above ? value(below) : value(below) + ((value(above) - value(below)) * (size - below.size)) / (above.size - below.size);
                });
                return { ...ends, clamp: format({ min: ends.min * sizes.min, max: ends.max * sizes.max }) };
            };
            return { step, size: sizes, clamp, leading: measure(leading, Struct.get('ratio')), tracking: measure(tracking, Struct.get('em')), violation: Option.fromNullishOr(wcagViolation) };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toRem = (px: number): string => `${Number.round(px / 16, 4) + 0}rem`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypeScale };
