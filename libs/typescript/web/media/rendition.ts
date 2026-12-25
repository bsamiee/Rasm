import { Array, ByteSize, Equivalence, Option, Order, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const extent = Schema.Int.check(Schema.isGreaterThan(0));
const unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const span = (bound: Schema.Codec<number>) => Schema.Struct({ minimum: bound, maximum: bound }).check(Schema.makeFilter(({ minimum, maximum }) => minimum <= maximum, { expected: 'minimum at most maximum' }));
const Widths = Schema.TaggedUnion({
    Layout: { slots: extent.pipe(span, Schema.NonEmptyArray), density: span(Schema.Finite.check(Schema.isGreaterThan(0))) },
    Bytes: { minimum: extent, step: Schema.ByteSize.check(Schema.makeFilter((step) => !ByteSize.isZero(step), { expected: 'byte step above zero' })), limit: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)) },
});

const tuned = { quality: Schema.optionalKey(Schema.Union([unit, Schema.Literal('lossless')])), effort: Schema.optionalKey(unit) };
const Format = Schema.Union([
    Schema.Struct({ mime: Schema.Literal('image/jxl'), ...tuned, progressive: Schema.optionalKey(Schema.Boolean) }),
    Schema.Struct({ mime: Schema.Literal('image/avif'), ...tuned }),
    Schema.Struct({ mime: Schema.Literal('image/webp'), ...tuned }),
    Schema.Struct({ mime: Schema.Literal('image/jpeg'), quality: Schema.optionalKey(unit) }),
    Schema.Struct({ mime: Schema.Literal('image/png') }),
]).pipe(Schema.toTaggedUnion('mime'));

class Rendition extends Schema.Class<Rendition, { readonly brand: unique symbol }>('Rendition')({ width: extent, height: extent, mime: Schema.TemplateLiteral(['image/', Schema.String]), size: Schema.ByteSize }) {
    static readonly Format = Format;
    static readonly FocalPoint = Schema.Struct({ x: unit, y: unit }).pipe(Schema.brand('Rendition.FocalPoint'));
    static readonly Ladder = Schema.Struct({
        widths: Widths,
        formats: Schema.NonEmptyArray(Format).check(Schema.makeFilter((formats) => Array.dedupeWith(formats, Equivalence.Struct({ mime: Equivalence.String })).length === formats.length, { expected: 'one row per format' })),
    }).pipe(Schema.brand('Rendition.Ladder'));
    static readonly next = ({ widths }: typeof Rendition.Ladder.Type, width: number, rungs: readonly Pick<Rendition, 'width' | 'size'>[]): Option.Option<number> =>
        Widths.match(widths, {
            Layout: ({ slots, density }) => {
                const densities = Array.dedupe([density.minimum, ...Array.range(Math.ceil(density.minimum), Math.floor(density.maximum)).filter((ratio) => ratio <= density.maximum), density.maximum]);
                const candidates = Array.sort(Array.dedupe(slots.flatMap(({ minimum, maximum }) => Array.cartesianWith([minimum, maximum], densities, (rendered, ratio) => Math.min(width, Math.ceil(rendered * ratio))))), Order.flip(Order.Number));
                return Option.match(Array.last(rungs), { onNone: () => Array.head(candidates), onSome: (last) => Array.findFirst(candidates, (candidate) => candidate < last.width) });
            },
            Bytes: ({ minimum, step, limit }) =>
                Array.match(rungs, {
                    onEmpty: () => Option.some(width),
                    onNonEmpty: (sized) => {
                        const top = Array.headNonEmpty(sized);
                        const last = Array.lastNonEmpty(sized);
                        const gap = Math.max(ByteSize.toUnit(step, 'B'), (ByteSize.toUnit(top.size, 'B') * (1 - (minimum / top.width) ** 2)) / (limit - 1));
                        const scaled = sized.length < limit - 1 ? Math.floor(last.width * Math.sqrt(Math.max(0, 1 - gap / ByteSize.toUnit(last.size, 'B')))) : minimum;
                        return Option.liftPredicate(Math.max(minimum, scaled), (next) => next < last.width);
                    },
                }),
        });

    static readonly srcset = <R extends Pick<Rendition, 'width'>>(renditions: readonly R[], url: (rendition: R) => string): string => renditions.map((rendition) => `${url(rendition)} ${rendition.width}w`).join(', ');
    static readonly sources = <R extends Pick<Rendition, 'mime'>>(renditions: readonly R[]) =>
        Array.sort(
            Record.values(Array.groupBy(renditions, (rendition): string => rendition.mime)).map((group) => ({ mime: Array.headNonEmpty(group).mime, renditions: group })),
            Order.mapInput(Order.Number, ({ mime }: { readonly mime: R['mime'] }) =>
                Option.getOrElse(
                    Array.findFirstIndex(Struct.keys(Format.cases), (format) => format === mime),
                    () => Format.members.length,
                ),
            ),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendition };
