import { Array, ByteSize, Equivalence, Number, Option, Order, Schema } from 'effect';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

const { width } = Rendition.fields;
const range = (bound: Schema.Codec<number>) => Schema.Struct({ minimum: bound, maximum: bound }).check(Schema.makeFilter(({ minimum, maximum }) => minimum <= maximum, { expected: 'minimum at most maximum' }));
const Widths = Schema.TaggedUnion({
    Layout: { slots: width.pipe(range, Schema.NonEmptyArray), density: range(Schema.Finite.check(Schema.isGreaterThan(0))) },
    Bytes: { minimumWidth: width, minimumStep: Schema.ByteSize.check(Schema.makeFilter((step) => !ByteSize.isZero(step), { expected: 'byte step above zero' })), maximumCount: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)) },
});

class Ladder extends Schema.Class<Ladder, { readonly brand: unique symbol }>('Ladder')({
    widths: Widths,
    formats: Schema.NonEmptyArray(Rendition.Format).check(Schema.makeFilter((formats) => Array.dedupeWith(formats, Equivalence.Struct({ mime: Equivalence.String })).length === formats.length, { expected: 'one row per format' })),
}) {
    nextWidth(sourceWidth: number, renditions: readonly Pick<Rendition, 'width' | 'size'>[]): Option.Option<number> {
        const candidates = Widths.match(this.widths, {
            Layout: ({ slots, density }) => {
                const densities = Array.range(Math.floor(density.minimum), Math.ceil(density.maximum)).map(Number.clamp(density));
                return slots.flatMap(({ minimum, maximum }) => Array.cartesianWith([minimum, maximum], densities, (slotWidth, ratio) => Number.min(sourceWidth, Math.ceil(slotWidth * ratio))));
            },
            Bytes: ({ minimumWidth, minimumStep, maximumCount }) =>
                Array.match(renditions, {
                    onEmpty: () => [sourceWidth],
                    onNonEmpty: (rungs) => {
                        const top = Array.headNonEmpty(rungs);
                        const last = Array.lastNonEmpty(rungs);
                        const evenStep = (ByteSize.toUnit(top.size, 'B') * (1 - (minimumWidth / top.width) ** 2)) / (maximumCount - 1);
                        const sizeRatio = 1 - Number.max(ByteSize.toUnit(minimumStep, 'B'), evenStep) / ByteSize.toUnit(last.size, 'B');
                        return [rungs.length < maximumCount - 1 ? Number.max(minimumWidth, Math.floor(last.width * Math.sqrt(Number.max(0, sizeRatio)))) : minimumWidth];
                    },
                }),
        });
        const narrower = candidates.filter((candidate) => candidate < (renditions.at(-1)?.width ?? Infinity));
        return Option.map(Option.liftPredicate(narrower, Array.isArrayNonEmpty), Array.max(Order.Number));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ladder };
