import { Region } from '@rasm/vector/painting/region';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Function, Option, Order, Struct } from 'effect';
import { Script } from 'icu';
import { Line } from '#/composition/line';
import type { Metrics } from '#/font/metrics';
import { Outline } from '#/shaping/outline';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARK = 0.5;
const UNMARKED = /^[\p{Z}\p{P}\p{Cc}\p{Cf}\p{Cn}]$/u;
const SYMBOLS = new Set('#%‰‱٪؉؊&⁊@§¶⁋⁓〽');
const CJK = new Set([Script.Han, Script.Hiragana, Script.Katakana, Script.Bopomofo, Script.Hangul].map((script) => script.shortName()));
const KINDS = {
    underline: { sign: -1, skips: true, zero: () => 0, stroke: ({ underline }) => underline },
    overline: { sign: 1, skips: true, zero: ({ extents }) => extents.horizontal.ascender, stroke: ({ underline: { thickness }, extents }) => ({ position: extents.horizontal.ascender + thickness / 2, thickness }) },
    'line-through': { sign: 1, skips: false, zero: () => 0, stroke: ({ strikeout }) => strikeout },
} as const satisfies Record<string, { readonly sign: number; readonly skips: boolean; readonly zero: (metrics: Metrics) => number; readonly stroke: (metrics: Metrics) => { readonly position: number; readonly thickness: number } }>;
const INKED = {
    auto: (shaped: ShapedText) => ScriptRun.of(shaped.text, shaped.span).some(({ code }) => !CJK.has(code)),
    all: Function.constTrue,
    none: Function.constFalse,
} as const satisfies Record<string, (shaped: ShapedText) => boolean>;
const PLACEMENTS = {
    over: ({ ascender, descender }) => ascender - descender * MARK,
    under: ({ ascender, descender }) => descender - ascender * MARK,
} as const satisfies Record<string, (extents: Metrics['extents']['horizontal']) => number>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const shapedRuns = (line: Line) => line.placed().flatMap(({ run, left }) => Line.Run.match(run, { Shaped: (shaped) => [{ ...shaped, left }], Inline: () => [] }));
const Decoration = {
    of: (line: Line, options: { readonly kind: keyof typeof KINDS; readonly thickness: Option.Option<number>; readonly offset: Option.Option<number>; readonly skipInk: keyof typeof INKED }) => {
        const row = KINDS[options.kind];
        const runs = shapedRuns(line);
        const ink = Region.of(Path.concat(...runs.filter(({ shaped }) => row.skips && INKED[options.skipInk](shaped)).map(({ shaped, face, font, left }) => Outline.text(shaped, { font, unitsPerEm: face.unitsPerEm }).map((point) => Point.add(point, Point.of(left, 0))))));
        return runs.flatMap(({ shaped, face, font, left }) => {
            const metrics = face.metrics.at(font);
            const stroke = row.stroke(metrics);
            const thickness = Option.getOrElse(options.thickness, () => stroke.thickness * shaped.size);
            const position = Option.match(options.offset, { onNone: () => (stroke.position - (row.sign * stroke.thickness) / 2) * shaped.size, onSome: (distance) => row.zero(metrics) * shaped.size + row.sign * distance }) + (row.sign * thickness) / 2;
            const band = Box.make({ x: left, y: position - thickness / 2, width: shaped.advance(), height: thickness });
            const reach = band.pad(thickness, 0);
            const cuts = Array.sortWith(
                Array.getSomes(
                    ink
                        .combine(Region.of(Path.fromShape({ _tag: 'Rect', ...Struct.pick(reach, Struct.keys(Box.fields)) })), 'intersection')
                        .components()
                        .map((piece) => piece.bounds()),
                ),
                Struct.get('minX'),
                Order.Number,
            );
            const [last, drawn] = Array.mapAccum(cuts, band.minX, (start, cut) => [Math.max(start, cut.maxX + thickness), { start, end: Math.min(cut.minX - thickness, band.maxX) }] as const);
            return [...drawn, { start: last, end: band.maxX }].filter(({ start, end }) => end > start).map((segment) => ({ ...segment, position, thickness }));
        });
    },
    emphasis: (line: Line, mark: string, position: keyof typeof PLACEMENTS) =>
        shapedRuns(line).flatMap(({ shaped, face, font, level, left }) => {
            const drawn = ShapedText.of({ font, em: (units) => face.em(units) }, ShapedText.Run.make({ text: mark }), CharacterStyle.make({ size: shaped.size * MARK }));
            const shift = Point.of(-drawn.advance() / 2, PLACEMENTS[position](face.metrics.at(font).extents.horizontal) * shaped.size);
            const centered = ShapedText.make({ ...drawn, glyphs: drawn.glyphs.map((glyph) => ({ ...glyph, xOffset: glyph.xOffset + shift.x, yOffset: glyph.yOffset + shift.y })) });
            const [, pens] = Array.mapAccum(shaped.glyphs, left, (pen, { cluster, xAdvance }) => [pen + xAdvance, { cluster, box: Box.fromBounds({ minX: pen, minY: 0, maxX: pen + xAdvance, maxY: 0 }) }] as const);
            const graphemes = Span.graphemes(shaped.text, shaped.span).map((span) => ({ span, extent: Box.unionAll(pens.filter(({ cluster }) => span.contains(cluster)).map(Struct.get('box'))) }));
            return Array.match(graphemes, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((next) => Option.isNone(next.extent)) }).flatMap((group) =>
                Option.match(Array.headNonEmpty(group).extent, {
                    onNone: Array.empty,
                    onSome: (box) =>
                        group.flatMap(({ span }, at) =>
                            Iterator.from(span.slice(shaped.text)).every((character) => UNMARKED.test(character) && !SYMBOLS.has(character.normalize('NFKD'))) ? [] : [{ x: box.minX + box.width * Direction.toLeftFraction(Direction.ofLevel(level), (at + 0.5) / group.length), mark: centered }],
                        ),
                }),
            );
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Decoration };
