import { Direction } from '@rasm/harfbuzz/buffer';
import type { Font } from '@rasm/harfbuzz/font';
import { BaselineTag, MetricsTag, StyleTag } from '@rasm/harfbuzz/types';
import { Data, Option, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const IDEOGRAPHIC = { ascender: BaselineTag.IDEO_EMBOX_TOP_OR_RIGHT, descender: BaselineTag.IDEO_EMBOX_BOTTOM_OR_LEFT };

const SCRIPTS = {
    superscript: { rise: 1, size: { x: MetricsTag.SUPERSCRIPT_EM_X_SIZE, y: MetricsTag.SUPERSCRIPT_EM_Y_SIZE }, offset: { x: MetricsTag.SUPERSCRIPT_EM_X_OFFSET, y: MetricsTag.SUPERSCRIPT_EM_Y_OFFSET } },
    subscript: { rise: -1, size: { x: MetricsTag.SUBSCRIPT_EM_X_SIZE, y: MetricsTag.SUBSCRIPT_EM_Y_SIZE }, offset: { x: MetricsTag.SUBSCRIPT_EM_X_OFFSET, y: MetricsTag.SUBSCRIPT_EM_Y_OFFSET } },
};

// --- [TYPES] ---------------------------------------------------------------------------

type Edges = Record.ReadonlyRecord<'ascender' | 'descender', number>;
type Placement = Record.ReadonlyRecord<'size' | 'offset', Record.ReadonlyRecord<'x' | 'y', number>>;

class FontMetrics extends Data.Class<{
    readonly bounds: Record.ReadonlyRecord<'minX' | 'minY' | 'maxX' | 'maxY', number>;
    readonly typo: Option.Option<Edges>;
    readonly horizontal: Edges & { readonly lineGap: number };
    readonly vertical: Option.Option<Edges & { readonly lineGap: number }>;
    readonly clipping: Option.Option<Edges>;
    readonly ideographic: Option.Option<Edges>;
    readonly xHeight: Option.Option<number>;
    readonly capHeight: Option.Option<number>;
    readonly underline: { readonly position: number; readonly thickness: number };
    readonly strikeout: { readonly position: number; readonly thickness: number };
    readonly superscript: Option.Option<Placement>;
    readonly subscript: Option.Option<Placement>;
    readonly italicAngle: number;
}> {
    static readonly of = (font: Font, em: (units: number) => number, tables: Pick<FontMetrics, 'bounds' | 'typo'>) => {
        const unit = (units: number) => units / font.face.upem;
        const metricOf = (tag: MetricsTag) => Option.map(Option.fromUndefinedOr(font.getMetricPosition(tag)), em);
        const nonzero = (tag: MetricsTag) => Option.filter(metricOf(tag), (value) => value !== 0);
        const synthesized = (tag: MetricsTag) => em(font.getMetricPositionWithFallback(tag));
        const horizontal = Record.map({ ascender: MetricsTag.HORIZONTAL_ASCENDER, descender: MetricsTag.HORIZONTAL_DESCENDER, lineGap: MetricsTag.HORIZONTAL_LINE_GAP }, synthesized);
        const stroke = (size: MetricsTag, offset: MetricsTag, unstated: (thickness: number) => number) => {
            const thickness = synthesized(size);
            return { position: Option.match(nonzero(size), { onNone: () => unstated(thickness), onSome: () => synthesized(offset) }) - thickness / 2, thickness };
        };
        return new FontMetrics({
            bounds: Record.map(tables.bounds, unit),
            typo: Option.map(tables.typo, Record.map(unit)),
            horizontal,
            clipping: Option.all({ ascender: metricOf(MetricsTag.HORIZONTAL_CLIPPING_ASCENT), descender: Option.map(metricOf(MetricsTag.HORIZONTAL_CLIPPING_DESCENT), (depth) => -depth) }),
            vertical: Option.all({ ascender: metricOf(MetricsTag.VERTICAL_ASCENDER), descender: metricOf(MetricsTag.VERTICAL_DESCENDER), lineGap: metricOf(MetricsTag.VERTICAL_LINE_GAP) }),
            ideographic: Option.map(Option.firstSomeOf(Record.values(IDEOGRAPHIC).map((tag) => Option.fromUndefinedOr(font.getBaseline(tag, Direction.LTR, 'Hani')))), () => Record.map(IDEOGRAPHIC, (tag) => em(font.baseline(tag, Direction.LTR, 'Hani')))),
            xHeight: nonzero(MetricsTag.X_HEIGHT),
            capHeight: nonzero(MetricsTag.CAP_HEIGHT),
            underline: stroke(MetricsTag.UNDERLINE_SIZE, MetricsTag.UNDERLINE_OFFSET, (thickness) => -thickness),
            strikeout: stroke(MetricsTag.STRIKEOUT_SIZE, MetricsTag.STRIKEOUT_OFFSET, () => horizontal.ascender / 2),
            ...Record.map(SCRIPTS, ({ rise, size, offset }) => Option.all({ size: Option.all(Record.map(size, nonzero)), offset: Option.map(Option.all(Record.map(offset, metricOf)), ({ x, y }) => ({ x, y: y * rise })) })),
            italicAngle: font.style(StyleTag.SLANT_ANGLE),
        });
    };

    emBox(): Edges {
        const { ascender, descender } = this.typo.pipe(
            Option.filter((typo) => typo.ascender > 0 && typo.descender <= 0),
            Option.getOrElse(() => this.horizontal),
        );
        return { ascender: ascender / (ascender - descender), descender: descender / (ascender - descender) };
    }

    content(): Edges {
        const { ascender, descender } = this.emBox();
        return { ascender: Math.min(this.horizontal.ascender, ascender), descender: Math.max(this.horizontal.descender, descender) };
    }

    edges() {
        return { over: Option.match(this.capHeight, { onNone: () => 'text' as const, onSome: () => 'cap' as const }), under: 'alphabetic' as const };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontMetrics };
