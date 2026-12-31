import { Array, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const extent = Schema.Int.check(Schema.isGreaterThan(0));
const Fraction = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const encodingFields = { quality: Schema.optionalKey(Schema.Union([Fraction, Schema.Literal('lossless')])), effort: Schema.optionalKey(Fraction) };

const Format = Schema.Union([
    Schema.Struct({ mime: Schema.Literal('image/jxl'), ...encodingFields, progressive: Schema.optionalKey(Schema.Boolean) }),
    Schema.Struct({ mime: Schema.Literal('image/avif'), ...encodingFields }),
    Schema.Struct({ mime: Schema.Literal('image/webp'), ...encodingFields }),
    Schema.Struct({ mime: Schema.Literal('image/jpeg'), quality: Schema.optionalKey(Fraction) }),
    Schema.Struct({ mime: Schema.Literal('image/png') }),
]).pipe(Schema.toTaggedUnion('mime'));

class Rendition extends Schema.Class<Rendition, { readonly brand: unique symbol }>('Rendition')({ width: extent, height: extent, mime: Schema.TemplateLiteral(['image/', Schema.String]), size: Schema.ByteSize }) {
    static readonly FocalPoint = Schema.Struct({ x: Fraction, y: Fraction }).pipe(Schema.brand('Rendition.FocalPoint'));
    static readonly Format = Format;
    static readonly Fraction = Fraction;

    static readonly sources = <R extends Pick<Rendition, 'mime'>>(renditions: readonly R[]) => {
        const groups = Map.groupBy<Rendition['mime'], R>(renditions, Struct.get('mime'));
        return [...new Set<Rendition['mime']>(Struct.keys(Format.cases)).union(groups)].flatMap((mime) => Array.fromNullishOr(groups.get(mime)).map((group) => ({ mime, renditions: group })));
    };

    static readonly srcset = <R extends Pick<Rendition, 'width'>>(renditions: readonly R[], url: (rendition: R) => string): string => renditions.map((rendition) => `${url(rendition)} ${rendition.width}w`).join(', ');
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendition };
