import { Array, Equivalence, Option, Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const extent = Schema.Int.check(Schema.isGreaterThan(0));
const unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const format = Schema.Literals(['image/avif', 'image/webp', 'image/jpeg', 'image/png']);

class Rendition extends Schema.Class<Rendition, { readonly brand: unique symbol }>('Rendition')({
    width: extent,
    height: extent,
    mime: Schema.TemplateLiteral(['image/', Schema.String]),
    size: Schema.ByteSize,
}) {
    // --- [TARGETS]

    static readonly Format = format;
    static readonly Focus = class Focus extends Schema.Opaque<Focus>()(Schema.Struct({ x: unit, y: unit }).pipe(Schema.brand('Rendition.Focus'))) {};
    static readonly Ladder = class Ladder extends Schema.Opaque<Ladder>()(
        Schema.Struct({
            minimumWidth: extent,
            ratio: Schema.Finite.check(Schema.isGreaterThan(1)),
            formats: Schema.NonEmptyArray(Schema.Struct({ mime: format, quality: Schema.optionalKey(unit) })).check(Schema.makeFilter((formats) => Array.dedupeWith(formats, Equivalence.Struct({ mime: Equivalence.String })).length === formats.length, { expected: 'one row per format' })),
        }).pipe(Schema.brand('Rendition.Ladder')),
    ) {};
    static readonly widths = ({ minimumWidth, ratio }: typeof Rendition.Ladder.Type, width: number): readonly number[] => Array.unfold(0, (step) => Option.liftPredicate(Math.floor(width / ratio ** step), (scaled) => scaled >= minimumWidth).pipe(Option.map((scaled) => [scaled, step + 1] as const)));

    // --- [MARKUP]

    static readonly srcset = <R extends Pick<Rendition, 'width'>>(renditions: readonly R[], url: (rendition: R) => string): string => renditions.map((rendition) => `${url(rendition)} ${rendition.width}w`).join(', ');
    static readonly sources = <R extends Pick<Rendition, 'mime'>>(renditions: readonly R[]) => Record.values(Array.groupBy(renditions, (rendition): string => rendition.mime)).map((group) => ({ mime: Array.headNonEmpty(group).mime, renditions: group }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendition };
