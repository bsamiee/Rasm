import { Array, Data, Option, Order, Predicate, Record, Struct } from 'effect';
import { Script } from 'icu';
import { Line } from '#/composition/line';
import { Paragraph } from '#/composition/paragraph';
import { ShapedText } from '#/shaping/shaped-text';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Align = keyof typeof ALIGNS;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOPOMOFO = Script.Bopomofo.shortName();
const ALIGNS = {
    start: () => ({ lead: 0, gap: 0 }),
    center: (extra) => ({ lead: extra / 2, gap: 0 }),
    'space-between': (extra, gaps) => (gaps > 0 ? { lead: 0, gap: extra / gaps } : { lead: extra / 2, gap: 0 }),
    'space-around': (extra, gaps) => ({ lead: extra / (gaps + 1) / 2, gap: extra / (gaps + 1) }),
} as const satisfies Record<string, (extra: number, gaps: number) => { readonly lead: number; readonly gap: number }>;
const POSITIONS = {
    over: (base, annotation) => ({ rise: base.ascent + annotation.descent, ascent: base.ascent + annotation.ascent + annotation.descent, descent: base.descent }),
    under: (base, annotation) => ({ rise: -base.descent - annotation.ascent, ascent: base.ascent, descent: base.descent + annotation.ascent + annotation.descent }),
} as const satisfies Record<string, (base: Record<'ascent' | 'descent', number>, annotation: Record<'ascent' | 'descent', number>) => { readonly rise: number; readonly ascent: number; readonly descent: number }>;

// --- [MODELS] --------------------------------------------------------------------------

class Ruby extends Data.Class<{ readonly base: Paragraph; readonly annotation: Paragraph; readonly position: keyof typeof POSITIONS; readonly align: Align }> {
    static readonly of = (base: Paragraph, annotation: Paragraph, { position = 'over', align = 'space-around' }: Partial<Pick<Ruby, 'position' | 'align'>> = {}) => new Ruby({ base, annotation, position, align });

    inline(source: string, at: number) {
        const lines = Record.map({ base: this.base, annotation: this.annotation }, (paragraph) => Array.headNonEmpty(paragraph.compose(paragraph.measure(Infinity).width)));
        const width = Math.max(lines.base.advance(), lines.annotation.advance());
        const base = distribute({ paragraph: this.base, line: lines.base, width, align: this.align });
        const annotation = distribute({ paragraph: this.annotation, line: lines.annotation, width, align: this.align });
        const half = Option.match(Array.findFirst(this.annotation.items, Paragraph.Item.$is('Text')), { onNone: () => 0, onSome: ({ shaping }) => (shaping.face.aspect('ic-width') * shaping.style.size) / 2 });
        const hangs = (beside: number, inset: number) => (Option.exists(Option.fromUndefinedOr(source.codePointAt(beside)), (point) => point !== 0xff_fc) ? Math.min(inset, half) : 0);
        const [left, right] = Direction.toVisual(this.base.bidi.base(), hangs(at - 1, base.start), hangs(at + 1, base.end));
        const { rise, ascent, descent } = POSITIONS[this.position](base, annotation);
        return Object.assign(Paragraph.Styled.Inline({ span: Span.make({ start: at, end: at + 1 }), width: width - left - right, ascent, descent }), {
            base: { line: base.line, x: base.left - left, y: 0 },
            annotation: { line: annotation.line, x: annotation.left - left, y: rise },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const distribute = ({ paragraph: { text, bidi }, line, width, align }: { readonly paragraph: Paragraph; readonly line: Line; readonly width: number; readonly align: Align }) => {
    const blocks = ScriptRun.of(text)
        .filter(({ spacing, code }) => spacing === 'block' && code !== BOPOMOFO)
        .map(Struct.get('span'));
    const boundaries = Array.window(Span.graphemes(text), 2)
        .filter((pair) => pair.every(({ start }) => blocks.some((span) => span.contains(start))))
        .map(([, after]) => after.start);
    const extra = width - line.advance();
    const { lead, gap } = ALIGNS[align](extra, boundaries.length);
    const runs = Array.map(line.runs, (run) =>
        Line.Run.match(run, {
            Inline: (inline) => inline,
            Shaped: (held) => {
                const { glyphs, span } = held.shaped;
                const backward = held.level % 2 === 1;
                const order = glyphs.map(({ cluster }, index) => [cluster, index] as const);
                const carriers = new Map(backward ? order.toReversed() : order);
                const ends = new Map(Array.window([...Array.dedupe(glyphs.map(Struct.get('cluster')).toSorted(Order.Number)), span.end], 2).map(([own, next]) => [next, carriers.get(own)] as const));
                const taken = new Set(boundaries.map((boundary) => ends.get(boundary)).filter(Predicate.isNotUndefined));
                return { ...held, shaped: ShapedText.make({ ...held.shaped, glyphs: glyphs.map((glyph, index) => (taken.has(index) ? { ...glyph, xAdvance: glyph.xAdvance + gap, xOffset: glyph.xOffset + (backward ? gap : 0) } : glyph)) }) };
            },
        }),
    );
    const areas = Array.map(
        line.runs,
        Line.Run.match({
            Inline: ({ ascent, descent }) => ({ ascent, descent }),
            Shaped: ({ face, font, shaped }) => {
                const { ascender, descender } = face.metrics.at(font).extents.horizontal;
                return { ascent: ascender * shaped.size, descent: -descender * shaped.size };
            },
        }),
    );
    const end = extra - lead - gap * boundaries.length;
    return { line: Line.make({ ...line, runs }), start: lead, end, left: Direction.toVisual(bidi.base(), lead, end)[0], ascent: Array.max(Array.map(areas, Struct.get('ascent')), Order.Number), descent: Array.max(Array.map(areas, Struct.get('descent')), Order.Number) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ruby };
