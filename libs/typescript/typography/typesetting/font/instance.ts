import { Path } from '@rasm/vector/path';
import { Array, Data, Function, Number, Option, Order, Record, Schema, Struct } from 'effect';
import type { GlyphExtents } from 'harfbuzzjs';
import { Direction } from 'harfbuzzjs/engine/buffer';
import { GlyphClass } from 'harfbuzzjs/engine/face';
import type { Font } from 'harfbuzzjs/font';
import type { FontFace } from '#/font/face';
import { MathTable } from '#/font/math-table';
import type { FontMetrics } from '#/font/metrics';
import { Paint } from '#/font/paint';
import type { CharacterStyle } from '#/style/character';
import { ShapedText } from '#/text/shaped-text';
import type { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const SIDES = { left: { feature: 'lfbd', direction: Direction.LTR }, right: { feature: 'rtbd', direction: Direction.RTL } } as const;
const GLYPH_CLASSES = Array.sortWith(Struct.keys(GlyphClass), (name) => GlyphClass[name], Order.Number);
const ASPECTS: Record.ReadonlyRecord<Option.Option.Value<CharacterStyle['sizeAdjust']>['metric'], (font: FontInstance) => number> = {
    'ex-height': (font) => Option.getOrElse(Option.firstSomeOf([font.metrics.xHeight, font.height(0x78)]), () => 0.5),
    'cap-height': (font) => Option.getOrElse(Option.firstSomeOf([font.metrics.capHeight, font.height(0x48)]), () => font.metrics.horizontal.ascender),
    'ch-width': (font) => Option.getOrElse(advanceOf(font, 0x30), () => 0.5),
    'ic-width': (font) => Option.getOrElse(advanceOf(font, 0x6c_34), () => 1),
    'ic-height': (font) => Option.match(font.face.glyph(0x6c_34), { onNone: () => 1, onSome: (glyph) => font.fromPosition(Math.abs(font.font.glyphVAdvance(glyph))) }),
};
const UNKERNED = ['kern', 'vkrn'].map((tag) => ({ tag, value: 0 }));

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Parameters<typeof ShapedText.of>[2];

class FontInstance extends Data.Class<{ readonly face: FontFace; readonly character: CharacterStyle; readonly synthesis: { readonly bold: boolean; readonly slant: number }; readonly coordinates: Record.ReadonlyRecord<string, number>; readonly font: Font; readonly metrics: FontMetrics }> {
    readonly #glyphs = GLYPHS(this.font);

    fromPosition(position: number) {
        return position / this.face.scale;
    }
    toPosition(em: number) {
        return em * this.face.scale;
    }
    restyle(character: CharacterStyle) {
        return new FontInstance({ ...this, character });
    }
    shape(text: string, options: Options = {}) {
        return ShapedText.of(this, text, options);
    }
    kerning(text: string, options: Options = {}): (preceding: Span, following: Span) => number {
        const { kerned, unkerned } = Record.map({ kerned: [], unkerned: UNKERNED }, (added) => this.shape(text, { ...options, features: [...(options.features ?? []), ...added] }).glyphs);
        const shift = (glyphs: ShapedText['glyphs'], from: number, to: number) => Number.sumAll(glyphs.slice(from, to).map(Struct.get('xAdvance'))) + Array.getUnsafe(glyphs, to).xOffset - Array.getUnsafe(glyphs, from).xOffset;
        const edges = (span: Span) => {
            const first = kerned.findIndex(({ cluster }) => span.contains(cluster));
            return first === -1 ? Option.none() : Option.some({ first, last: kerned.findLastIndex(({ cluster }) => span.contains(cluster)) });
        };
        return (preceding, following) =>
            Option.zipWith(edges(preceding), edges(following), (own, next) => {
                const [left, right] = own.first < next.first ? [own.last, next.first] : [next.last, own.first];
                return shift(kerned, left, right) - shift(unkerned, left, right);
            }).pipe(Option.getOrElse(() => 0));
    }
    aspect(metric: keyof typeof ASPECTS) {
        return ASPECTS[metric](this);
    }
    height(codePoint: number) {
        return this.face.glyph(codePoint).pipe(
            Option.flatMap((glyph) => this.extents(glyph)),
            Option.map(Struct.get('yBearing')),
        );
    }
    advance(codePoint: number) {
        return Option.getOrElse(advanceOf(this, codePoint), () => 0) * this.character.size;
    }
    extents(glyph: number) {
        return this.#glyphs.extents.getOrInsertComputed(glyph, () =>
            Option.map(
                Option.fromUndefinedOr(this.font.glyphExtents(glyph)),
                Record.map((units) => this.fromPosition(units)),
            ),
        );
    }
    outline(glyph: number) {
        return this.#glyphs.outlines.getOrInsertComputed(glyph, () => decodePath(this.font.glyphToPath(glyph)).map(({ x, y }) => ({ x: this.fromPosition(x), y: this.fromPosition(y) })));
    }
    glyphClass(glyph: number) {
        return this.#glyphs.classes.getOrInsertComputed(glyph, () => Array.getUnsafe(GLYPH_CLASSES, this.face.handle.getGlyphClass(glyph)));
    }
    paint(glyph: number, options: Parameters<typeof Paint.of>[2]) {
        return Paint.of(this, glyph, options);
    }
    opticalBound(glyph: number, side: keyof typeof SIDES): Option.Option<number> {
        const { feature, direction } = SIDES[side];
        const lookups = this.face.layout.lookups('GPOS', feature);
        const distances = this.face.tables.opticalBounds[side];
        const stated = lookups.length > 0 ? Option.some(this.fromPosition(Number.sumAll(lookups.map((lookup) => this.font.getLookupOpticalBound(lookup, direction, glyph))))) : Option.none();
        return Option.orElse(stated, () => (distances.size > 0 ? Option.some(this.face.em(distances.get(glyph) ?? 0)) : Option.none()));
    }
    ligatureCarets(glyph: number): readonly number[] {
        return Array.match(this.font.getLigatureCarets(Direction.LTR, glyph), { onEmpty: () => (this.face.tables.ligatureCarets.get(glyph) ?? []).map((units) => this.face.em(units)), onNonEmpty: Array.map((units) => this.fromPosition(units)) });
    }
    math() {
        return MathTable.of(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const advanceOf = (font: FontInstance, codePoint: number) => Option.map(font.face.glyph(codePoint), (glyph) => font.fromPosition(font.font.glyphHAdvance(glyph)));
const GLYPHS = Function.memoize((_: Font) => ({ extents: new Map<number, Option.Option<GlyphExtents>>(), outlines: new Map<number, Path>(), classes: new Map<number, keyof typeof GlyphClass>() }));
const decodePath = Schema.decodeSync(Path.Svg);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontInstance };
