import { Array, ByteSize, Equivalence, Number, Option, Schema } from 'effect';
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
        return Widths.match(this.widths, {
            Layout: ({ slots, density }) => {
                const limit = renditions.at(-1)?.width ?? Infinity;
                const widest = (slot: number) => {
                    const largest = Number.min(sourceWidth, Math.ceil(slot * density.maximum));
                    const candidate = largest < limit ? largest : Math.ceil(slot * Number.max(density.minimum, Math.floor((limit - 1) / slot)));
                    return candidate < limit ? candidate : 0;
                };
                return Option.liftPredicate(
                    slots.reduce((best, { minimum, maximum }) => Math.max(best, widest(minimum), widest(maximum)), 0),
                    (candidate) => candidate > 0,
                );
            },
            Bytes: ({ minimumWidth, minimumStep, maximumCount }) =>
                Array.match(renditions, {
                    onEmpty: () => Option.some(sourceWidth),
                    onNonEmpty: (rungs) => {
                        const top = Array.headNonEmpty(rungs);
                        const last = Array.lastNonEmpty(rungs);
                        const evenStep = (ByteSize.toUnit(top.size, 'B') * (1 - (minimumWidth / top.width) ** 2)) / (maximumCount - 1);
                        const sizeRatio = 1 - Number.max(ByteSize.toUnit(minimumStep, 'B'), evenStep) / ByteSize.toUnit(last.size, 'B');
                        return Option.liftPredicate(rungs.length < maximumCount - 1 ? Number.max(minimumWidth, Math.floor(last.width * Math.sqrt(Number.max(0, sizeRatio)))) : minimumWidth, (candidate) => candidate < last.width);
                    },
                }),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ladder };
