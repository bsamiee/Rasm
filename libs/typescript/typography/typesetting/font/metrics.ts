import { Option, Record, Schema, Struct } from 'effect';
import { Direction } from 'harfbuzzjs/engine/buffer';
import { MetricsTag } from 'harfbuzzjs/engine/font';
import { BaselineTag, StyleTag } from 'harfbuzzjs/engine/types';
import type { Font } from 'harfbuzzjs/font';
import type { Tables } from '#/font/tables';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPTS = {
    superscript: { rise: 1, size: { x: MetricsTag.SUPERSCRIPT_EM_X_SIZE, y: MetricsTag.SUPERSCRIPT_EM_Y_SIZE }, offset: { x: MetricsTag.SUPERSCRIPT_EM_X_OFFSET, y: MetricsTag.SUPERSCRIPT_EM_Y_OFFSET } },
    subscript: { rise: -1, size: { x: MetricsTag.SUBSCRIPT_EM_X_SIZE, y: MetricsTag.SUBSCRIPT_EM_Y_SIZE }, offset: { x: MetricsTag.SUBSCRIPT_EM_X_OFFSET, y: MetricsTag.SUBSCRIPT_EM_Y_OFFSET } },
};
const IDEOGRAPHIC = { script: 'Hani', edges: { ascender: BaselineTag.IDEO_EMBOX_TOP_OR_RIGHT, descender: BaselineTag.IDEO_EMBOX_BOTTOM_OR_LEFT } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Extents = Schema.Struct(Struct.Record(['ascender', 'descender', 'lineGap'], Schema.Finite));
const Edges = Extents.mapFields(Struct.omit(['lineGap']));
const Stroke = Schema.Struct(Struct.Record(['position', 'thickness'], Schema.Finite));
class Metrics extends Schema.Class<Metrics, { readonly brand: unique symbol }>('Metrics')({
    extents: Schema.Struct({ horizontal: Extents, ...Struct.Record(['clipping', 'typo', 'ideographic'], Schema.OptionFromOptionalKey(Edges)), vertical: Schema.OptionFromOptionalKey(Extents) }),
    ...Struct.Record(['xHeight', 'capHeight'], Schema.OptionFromOptionalKey(Schema.Finite)),
    ...Struct.Record(['underline', 'strikeout'], Stroke),
    ...Struct.Record(['superscript', 'subscript'], Schema.OptionFromOptionalKey(Schema.Struct(Struct.Record(['size', 'offset'], Schema.Struct(Struct.Record(['x', 'y'], Schema.Finite)))))),
    bounds: Schema.Struct(Struct.Record(['minX', 'minY', 'maxX', 'maxY'], Schema.Finite)),
    italicAngle: Schema.Finite,
}) {
    static readonly of = ({ font, tables }: { readonly font: Font; readonly tables: Pick<Tables, 'bounds' | 'typo'> }) => {
        const em = (units: number) => units / font.face.upem;
        return Metrics.#read(font, { bounds: Record.map(tables.bounds, em), typo: Option.map(tables.typo, Record.map(em)) });
    };
    static readonly #read = (font: Font, { bounds, typo }: { readonly bounds: Metrics['bounds']; readonly typo: Metrics['extents']['typo'] }) => {
        const em = (units: number) => units / font.face.upem;
        const stated = (tag: MetricsTag) => Option.map(Option.fromUndefinedOr(font.getMetricPosition(tag)), em);
        const nonzero = (tag: MetricsTag) => Option.filter(stated(tag), (value) => value !== 0);
        const synthesized = (tag: MetricsTag) => em(font.getMetricPositionWithFallback(tag));
        const horizontal = Record.map({ ascender: MetricsTag.HORIZONTAL_ASCENDER, descender: MetricsTag.HORIZONTAL_DESCENDER, lineGap: MetricsTag.HORIZONTAL_LINE_GAP }, synthesized);
        const stroke = (size: MetricsTag, offset: MetricsTag, unstated: (thickness: number) => number) => {
            const thickness = synthesized(size);
            return { position: Option.match(nonzero(size), { onNone: () => unstated(thickness), onSome: () => synthesized(offset) }) - thickness / 2, thickness };
        };
        return Metrics.make({
            extents: {
                horizontal,
                clipping: Option.all({ ascender: stated(MetricsTag.HORIZONTAL_CLIPPING_ASCENT), descender: Option.map(stated(MetricsTag.HORIZONTAL_CLIPPING_DESCENT), (depth) => -depth) }),
                vertical: Option.all({ ascender: stated(MetricsTag.VERTICAL_ASCENDER), descender: stated(MetricsTag.VERTICAL_DESCENDER), lineGap: stated(MetricsTag.VERTICAL_LINE_GAP) }),
                typo,
                ideographic: Option.map(Option.firstSomeOf(Record.values(IDEOGRAPHIC.edges).map((tag) => Option.fromUndefinedOr(font.getBaseline(tag, Direction.LTR, IDEOGRAPHIC.script)))), () => Record.map(IDEOGRAPHIC.edges, (tag) => em(font.baseline(tag, Direction.LTR, IDEOGRAPHIC.script)))),
            },
            xHeight: nonzero(MetricsTag.X_HEIGHT),
            capHeight: nonzero(MetricsTag.CAP_HEIGHT),
            underline: stroke(MetricsTag.UNDERLINE_SIZE, MetricsTag.UNDERLINE_OFFSET, (thickness) => -thickness),
            strikeout: stroke(MetricsTag.STRIKEOUT_SIZE, MetricsTag.STRIKEOUT_OFFSET, () => horizontal.ascender / 2),
            ...Record.map(SCRIPTS, ({ rise, size, offset }) => Option.all({ size: Option.all(Record.map(size, nonzero)), offset: Option.map(Option.all(Record.map(offset, stated)), ({ x, y }) => ({ x, y: y * rise })) })),
            bounds,
            italicAngle: font.style(StyleTag.SLANT_ANGLE),
        });
    };

    at(font: Font) {
        return Metrics.#read(font, { bounds: this.bounds, typo: this.extents.typo });
    }
    emBox() {
        const { ascender, descender } = this.extents.typo.pipe(
            Option.filter((typo) => typo.ascender > 0 && typo.descender <= 0),
            Option.getOrElse(() => this.extents.horizontal),
        );
        return { ascender: ascender / (ascender - descender), descender: descender / (ascender - descender) };
    }
    edges() {
        return { over: Option.match(this.capHeight, { onNone: () => 'text' as const, onSome: () => 'cap' as const }), under: 'alphabetic' as const };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metrics };
