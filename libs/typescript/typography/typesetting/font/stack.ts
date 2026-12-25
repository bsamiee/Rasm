import { StyleTag } from '@rasm/harfbuzz/types';
import { CodePointSetData } from '@rasm/icu/icu4x';
import { Array, Data, Function, Match, Number, Option, Order, type Record } from 'effect';
import type { FontFace } from '#/font/face';
import type { FontInstance } from '#/font/instance';
import { CharacterStyle } from '#/style/character';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const THRESHOLDS = { weight: { min: 400, max: 500 }, width: 100, oblique: 11, bold: 600 } as const;
const SHEARS = { auto: ['Italic', 'Oblique'], 'oblique-only': ['Oblique'], none: [] } as const satisfies Record<CharacterStyle['synthesis']['style'], readonly CharacterStyle['slope']['_tag'][]>;
const PRESENTATIONS: Record<CharacterStyle['emoji'], { readonly presented: Presentation; readonly pictographic: readonly Presentation[] }> = {
    normal: { presented: 'emoji', pictographic: [] },
    unicode: { presented: 'emoji', pictographic: ['text'] },
    emoji: { presented: 'emoji', pictographic: ['emoji'] },
    text: { presented: 'text', pictographic: ['text'] },
};

// --- [TYPES] ---------------------------------------------------------------------------

type Range = { readonly min: number; readonly max: number };
type Search = { readonly from: number; readonly up: boolean; readonly bound: number; readonly open: boolean };
type Descriptor = { readonly face: FontFace; readonly width: Range; readonly weight: Range; readonly italic: Option.Option<Range>; readonly oblique: Option.Option<Range>; readonly lean: number };
type Stage = { readonly read: (descriptor: Descriptor) => Option.Option<Range>; readonly search: Search; readonly sloped: boolean };
type Presentation = NonNullable<Parameters<FontFace['covers']>[1]>;
type Piece = { readonly length: number; readonly font: Option.Option<FontInstance> };

class FontStack extends Data.Class<{ readonly families: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<FontFace>> }> {
    readonly #settings = Function.memoize((style: CharacterStyle) => {
        const matched = this.match(style);
        const aspect = Option.map(style.sizeAdjust, ({ metric, value }) => ({ metric, ratio: Match.valueTags(value, { FromFont: () => Array.headNonEmpty(matched).face.aspect(metric), Number: ({ ratio }) => ratio }) }));
        const fonts = Option.match(aspect, { onNone: () => matched, onSome: ({ metric, ratio }) => Array.map(matched, ({ face, synthesis }) => face.at(CharacterStyle.make({ ...style, size: (style.size * ratio) / face.aspect(metric) }), synthesis)) });
        return { fonts, pieces: new Map<string, readonly Piece[]>() };
    });

    match(settings?: Parameters<typeof CharacterStyle.of>[0]): Array.NonEmptyReadonlyArray<FontInstance> {
        const style = CharacterStyle.of(settings);
        const { stages, shear } = CharacterStyle.Slope.match(style.slope, {
            Normal: () => {
                const italic = slanted('italic', 1);
                const oblique = slanted('oblique', 1);
                return { stages: [oblique(up(0)), italic(up(0)), oblique(down(0)), italic(down(0))], shear: 0 };
            },
            Italic: ({ slant }) => {
                const angle = style.angle();
                const italic = slanted('italic', 1, Option.as(slant, Math.sign(angle)));
                const oblique = slanted('oblique', Math.sign(angle));
                return { stages: [italic(up(1)), italic(down(1, 0, true)), oblique(up(THRESHOLDS.oblique)), oblique(down(THRESHOLDS.oblique, 0, true)), italic(down(0), false), oblique(down(0), false)], shear: angle };
            },
            Oblique: ({ angle }) => {
                const italic = slanted('italic', angle < 0 ? -1 : 1);
                const oblique = slanted('oblique', angle < 0 ? -1 : 1);
                const magnitude = Math.abs(angle);
                const near = magnitude >= THRESHOLDS.oblique ? [oblique(up(magnitude)), oblique(down(magnitude, 0, true)), italic(up(1)), italic(down(1, 0, true))] : [oblique(up(magnitude, magnitude)), oblique(down(magnitude, 0, true)), oblique(up(magnitude)), italic(down(1, 0, true)), italic(up(1))];
                return { stages: [...near, oblique(down(0), false), italic(down(0), false)], shear: angle };
            },
        });
        const { weight, width } = style;
        const widths = width <= THRESHOLDS.width ? [down(width), up(width)] : [up(width), down(width)];
        const lighter = weight < THRESHOLDS.weight.min ? [down(weight), up(weight)] : [up(weight), down(weight)];
        const weights = Number.between(weight, { minimum: THRESHOLDS.weight.min, maximum: THRESHOLDS.weight.max }) ? [up(weight, THRESHOLDS.weight.max), down(weight), up(THRESHOLDS.weight.max)] : lighter;
        return Array.map(this.families, (faces) => {
            const sloped = narrow(narrow(Array.map(faces, describe), widths.map(dimension('width'))).descriptors, stages);
            const { face, weight: range } = Array.headNonEmpty(narrow(sloped.descriptors, weights.map(dimension('weight'))).descriptors);
            return face.at(style, { bold: style.synthesis.weight === 'auto' && weight >= THRESHOLDS.bold && range.max < THRESHOLDS.bold, slant: !sloped.sloped && SHEARS[style.synthesis.style].some((tag) => tag === style.slope._tag) ? shear : 0 });
        });
    }
    runs(text: string, settings?: Parameters<typeof CharacterStyle.of>[0], range: Span = Span.of(text)): Array.NonEmptyReadonlyArray<{ readonly span: Span; readonly font: FontInstance }> {
        const style = CharacterStyle.of(settings);
        const first = Array.headNonEmpty(this.#settings(style).fonts);
        return Array.map(
            Array.match(
                this.#pieces(text, style, range).map(({ span, font }) => ({ span, font: Option.getOrElse(font, () => first) })),
                { onEmpty: () => Array.of(Array.of({ span: range, font: first })), onNonEmpty: Array.groupWith((left, right) => left.font === right.font) },
            ),
            (group) => ({ font: Array.headNonEmpty(group).font, span: Span.between(Array.headNonEmpty(group).span.start, Array.lastNonEmpty(group).span.end) }),
        );
    }
    missing(text: string, settings?: Parameters<typeof CharacterStyle.of>[0]) {
        return Array.dedupe(this.#pieces(text, CharacterStyle.of(settings), Span.of(text)).flatMap(({ span, font }) => (Option.isNone(font) ? [span.slice(text)] : [])));
    }
    #pieces(text: string, style: CharacterStyle, range: Span) {
        const { fonts, pieces } = this.#settings(style);
        return Span.graphemes(text, range).flatMap(
            ({ start, ...unit }) =>
                Array.mapAccum(
                    pieces.getOrInsertComputed(text.slice(start, unit.end), (grapheme) => resolve(fonts, style.emoji, grapheme)),
                    start,
                    (offset, { length, font }) => [offset + length, { span: Span.between(offset, offset + length), font }] as const,
                )[1],
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const up = (from: number, bound = Infinity, open = false): Search => ({ from, up: true, bound, open });
const down = (from: number, bound = -Infinity, open = false): Search => ({ from, up: false, bound, open });
const mirrored = ({ min, max }: Range): Range => ({ min: -max, max: -min });
const dimension =
    (key: 'width' | 'weight') =>
    (search: Search): Stage => ({ read: (descriptor) => Option.some(descriptor[key]), search, sloped: true });
const slanted =
    (key: 'italic' | 'oblique', sign: number, side: Option.Option<number> = Option.none()) =>
    (search: Search, sloped = true): Stage => ({ read: (descriptor) => Option.map(Option.exists(side, (direction) => descriptor.lean * direction < 0) ? Option.none() : descriptor[key], (range) => (sign > 0 ? range : mirrored(range))), search, sloped });
const describe = (face: FontFace): Descriptor => {
    const axis = (tag: string) => Array.findFirst(face.axes, (entry) => entry.tag === tag);
    const lean = -face.metrics.italicAngle;
    const italic = face.italic > 0 || lean > 0;
    return {
        face,
        width: Option.getOrElse(axis(StyleTag.WIDTH), () => ({ min: face.width, max: face.width })),
        weight: Option.getOrElse(axis(StyleTag.WEIGHT), () => ({ min: face.weight, max: face.weight })),
        italic: Option.orElse(axis(StyleTag.ITALIC), () => (italic ? Option.some({ min: 1, max: 1 }) : Option.none())),
        oblique: axis(StyleTag.SLANT_ANGLE).pipe(
            Option.map(mirrored),
            Option.orElse(() => (italic ? Option.none() : Option.some({ min: lean, max: lean }))),
        ),
        lean,
    };
};
const narrow = (descriptors: Array.NonEmptyReadonlyArray<Descriptor>, stages: readonly Stage[]) => {
    const narrowed = Array.findFirst(stages, ({ read, search: { from, up: rising, bound, open }, sloped }) => {
        const reached = descriptors.flatMap((descriptor) =>
            Option.toArray(read(descriptor)).flatMap(({ min, max }) => {
                const value = rising ? Math.max(from, min) : Math.min(from, max);
                return (!open || value !== bound) && Number.between(value, { minimum: Math.max(rising ? from : bound, min), maximum: Math.min(rising ? bound : from, max) }) ? [value] : [];
            }),
        );
        return Array.match(reached, {
            onEmpty: Option.none,
            onNonEmpty: (values) => {
                const nearest = Array.min(values, rising ? Order.Number : Order.flip(Order.Number));
                const matches = descriptors.filter((descriptor) => Option.exists(read(descriptor), ({ min, max }) => Number.between(nearest, { minimum: min, maximum: max })));
                return Option.map(Option.liftPredicate(matches, Array.isArrayNonEmpty), (remaining) => ({ descriptors: remaining, sloped }));
            },
        });
    });
    return Option.getOrElse(narrowed, () => ({ descriptors, sloped: true }));
};
const resolve = (fonts: Array.NonEmptyReadonlyArray<FontInstance>, emoji: CharacterStyle['emoji'], grapheme: string): readonly Piece[] => {
    const covering = (unit: string) => {
        const [first = '', selector = '', ...rest] = unit;
        const point = first.codePointAt(0) ?? 0;
        const { presented, pictographic } = PRESENTATIONS[emoji];
        const pictographicPresentations = CodePointSetData.extendedPictographicForChar(point) ? pictographic : [];
        const tiers = [
            ...(CodePointSetData.emojiPresentationForChar(point) ? [presented] : pictographicPresentations).map((presentation) => (face: FontFace) => face.covers(unit, presentation)),
            (face: FontFace) => face.covers(unit),
            ...(CodePointSetData.variationSelectorForChar(selector.codePointAt(0) ?? 0) ? [(face: FontFace) => face.covers([first, ...rest].join(''))] : []),
        ];
        return Array.findFirst(tiers, (covers) => Array.findFirst(fonts, ({ face }) => covers(face)));
    };
    const [, prefixes] = Array.mapAccum(grapheme, '', (text, character) => [text + character, text + character]);
    const prefix = Array.findFirst(prefixes.toReversed(), (unit) => Option.map(covering(unit), (font): Piece => ({ length: unit.length, font: Option.some(font) })));
    const covered = Option.match(prefix, { onNone: () => 0, onSome: ({ length }) => length });
    return [...Option.toArray(prefix), ...Array.fromIterable(grapheme.slice(covered)).map((unit) => ({ length: unit.length, font: covering(unit) }))];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontStack };
