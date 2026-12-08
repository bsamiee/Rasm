import { Array, Option, Predicate, Record, Schema, Struct } from 'effect';
import { type Font, MetricsTag } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import type { Tables } from '#/font/tables';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [MODELS] --------------------------------------------------------------------------

const Extents = Schema.Struct(Struct.Record(['ascender', 'descender', 'lineGap'], Schema.Finite));
class Stroke extends Schema.Opaque<Stroke>()(Schema.Struct(Struct.Record(['position', 'thickness'], Schema.Finite))) {}
const Shift = Schema.Struct(Struct.Record(['size', 'offset'], Schema.Struct(Struct.Record(['x', 'y'], Schema.Finite))));
class Metrics extends Schema.Class<Metrics, { readonly brand: unique symbol }>('Metrics')({
    extents: Schema.Struct({ horizontal: Extents, win: Schema.OptionFromOptionalKey(Extents.mapFields(Struct.omit(['lineGap']))), vertical: Schema.OptionFromOptionalKey(Extents) }),
    ...Struct.Record(['xHeight', 'capHeight'], Schema.OptionFromOptionalKey(Schema.Finite)),
    ...Struct.Record(['underline', 'strikeout'], Schema.OptionFromOptionalKey(Stroke)),
    ...Struct.Record(['superscript', 'subscript'], Schema.OptionFromOptionalKey(Shift)),
    bounds: Schema.Struct(Struct.Record(['minX', 'minY', 'maxX', 'maxY'], Schema.Finite)),
    italicAngle: Schema.Finite,
}) {
    static readonly of = ({ font, tables, axes }: { readonly font: Font; readonly tables: Tables; readonly axes: Face['axes'] }) => {
        const em = (units: number) => units / font.face.upem;
        const metric = (tag: MetricsTag) => Option.map(Option.fromUndefinedOr(font.getMetricPosition(tag)), em);
        const drawn = Option.filter(({ thickness }: Stroke) => thickness !== 0);
        const stroke = ([offset, width]: readonly [MetricsTag, MetricsTag]) => Option.zipWith(metric(offset), metric(width), (position, thickness) => ({ position: position - thickness / 2, thickness })).pipe(drawn);
        const shift = (position: 'SUPERSCRIPT' | 'SUBSCRIPT') => Option.all(Record.map({ size: 'SIZE', offset: 'OFFSET' } as const, (part) => Option.all(Record.map({ x: 'X', y: 'Y' } as const, (axis) => metric(MetricsTag[`${position}_EM_${axis}_${part}`])))));
        return Metrics.make({
            extents: {
                horizontal: Record.map(font.hExtents(), em),
                win: Option.all({ ascender: metric(MetricsTag.HORIZONTAL_CLIPPING_ASCENT), descender: metric(MetricsTag.HORIZONTAL_CLIPPING_DESCENT) }),
                vertical: Option.all({ ascender: metric(MetricsTag.VERTICAL_ASCENDER), descender: metric(MetricsTag.VERTICAL_DESCENDER), lineGap: metric(MetricsTag.VERTICAL_LINE_GAP) }),
            },
            ...Record.map({ xHeight: MetricsTag.X_HEIGHT, capHeight: MetricsTag.CAP_HEIGHT }, (tag) => Option.filter(metric(tag), Predicate.isTruthy)),
            underline: Option.orElse(stroke([MetricsTag.UNDERLINE_OFFSET, MetricsTag.UNDERLINE_SIZE]), () => Option.map(tables['CFF '], ({ topDict: { UnderlinePosition, UnderlineThickness, FontMatrix } }) => ({ position: UnderlinePosition * FontMatrix[3], thickness: UnderlineThickness * FontMatrix[3] })).pipe(drawn)),
            strikeout: stroke([MetricsTag.STRIKEOUT_OFFSET, MetricsTag.STRIKEOUT_SIZE]),
            superscript: shift('SUPERSCRIPT'),
            subscript: shift('SUBSCRIPT'),
            bounds: Record.map(Struct.renameKeys(tables.head, { xMin: 'minX', yMin: 'minY', xMax: 'maxX', yMax: 'maxY' }), em),
            italicAngle: Option.match(
                Array.findFirst(axes, ({ tag }) => tag === 'slnt'),
                { onNone: () => tables.post.italicAngle, onSome: Struct.get('value') },
            ),
        });
    };

    get edges() {
        return { over: Option.getOrElse(Option.firstSomeOf([Option.as(this.capHeight, 'cap' as const), Option.as(this.xHeight, 'ex' as const)]), () => 'text' as const), under: 'alphabetic' as const };
    }
    underlined(shaped: Pick<ShapedText, 'extents'>) {
        return Option.map(this.underline, (stroke) => Option.match(shaped.extents(), { onNone: () => stroke, onSome: ({ minY }) => ({ ...stroke, position: Math.min(stroke.position, minY - stroke.thickness - stroke.thickness / 2) }) }));
    }
    scripted(position: 'superscript' | 'subscript', size: number) {
        return Option.map(this[position], (placement) => ({ size: size * placement.size.y, shift: size * placement.offset.y * { superscript: 1, subscript: -1 }[position] }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metrics };
