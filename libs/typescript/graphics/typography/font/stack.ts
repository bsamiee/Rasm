import { Array, Data, Match, Number, Option, Order, pipe, Record, Struct } from 'effect';
import { StyleTag } from 'harfbuzzjs/constants';
import { CodePointSetData, Script } from 'icu';
import { Face } from '#/font/face';
import { CharacterStyle } from '#/style/character';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Range = { readonly min: number; readonly max: number };
type Search = { readonly from: number; readonly up: boolean; readonly bound: number; readonly open: boolean };
type Descriptor = { readonly face: Face; readonly width: Range; readonly weight: Range; readonly italic: Option.Option<Range>; readonly oblique: Option.Option<Range>; readonly lean: number };
type Stage = { readonly read: (descriptor: Descriptor) => Option.Option<Range>; readonly search: Search; readonly sloped: boolean };
type Presentation = NonNullable<Parameters<Face['covers']>[1]>;
type Matched = { readonly face: Face; readonly synthesis: typeof Face.Synthesis.Type };

// --- [CONSTANTS] -----------------------------------------------------------------------

const AXES = Record.map({ weight: StyleTag.WEIGHT, width: StyleTag.WIDTH, italic: StyleTag.ITALIC, slant: StyleTag.SLANT_ANGLE }, (tag) => String.fromCharCode(tag >>> 24, (tag >>> 16) & 0xff, (tag >>> 8) & 0xff, tag & 0xff));
const THRESHOLDS = { weight: { min: 400, max: 500 }, width: 100, oblique: 11, bold: 600 } as const;
const SIGNS = { clockwise: 1, counterclockwise: -1 } as const;
const SHEAR = CharacterStyle.fields.slope.schema.cases.Oblique.make({}).angle;
const SHEARS = {
    auto: { Normal: false, Italic: true, Oblique: true },
    'oblique-only': { Normal: false, Italic: false, Oblique: true },
    none: { Normal: false, Italic: false, Oblique: false },
} as const satisfies Record<CharacterStyle['synthesis']['style'], Record<CharacterStyle['slope']['_tag'], boolean>>;
const PRESENTATIONS: Record<CharacterStyle['emoji'], { readonly presented: Presentation; readonly pictographic: Option.Option<Presentation> }> = {
    normal: { presented: 'emoji', pictographic: Option.none() },
    unicode: { presented: 'emoji', pictographic: Option.some('text') },
    emoji: { presented: 'emoji', pictographic: Option.some('emoji') },
    text: { presented: 'text', pictographic: Option.some('text') },
};
const UNRESOLVED = new Set([Script.Common, Script.Inherited]);

// --- [MODELS] --------------------------------------------------------------------------

class FontStack extends Data.Class<{ readonly families: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<Face>> }> {
    static readonly of = (...families: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<Face>>) => new FontStack({ families });

    match(style: Pick<CharacterStyle, 'weight' | 'width' | 'slope' | 'synthesis'>): Array.NonEmptyReadonlyArray<Matched> {
        const { stages, shear } = CharacterStyle.fields.slope.schema.match(style.slope, {
            Normal: () => {
                const italic = slanted('italic', 1);
                const oblique = slanted('oblique', 1);
                return { stages: [oblique(up(0)), italic(up(0)), oblique(down(0)), italic(down(0))], shear: Option.none<number>() };
            },
            Italic: ({ slant }) => {
                const side = Option.map(slant, (direction) => SIGNS[direction]);
                const italic = slanted('italic', 1, side);
                const oblique = slanted(
                    'oblique',
                    Option.getOrElse(side, () => 1),
                );
                return {
                    stages: [italic(up(1)), italic(down(1, 0, true)), oblique(up(THRESHOLDS.oblique)), oblique(down(THRESHOLDS.oblique, 0, true)), italic(down(0), false), oblique(down(0), false)],
                    shear: Option.some(Option.getOrElse(side, () => 1) * SHEAR),
                };
            },
            Oblique: ({ angle }) => {
                const italic = slanted('italic', angle < 0 ? -1 : 1);
                const oblique = slanted('oblique', angle < 0 ? -1 : 1);
                const magnitude = Math.abs(angle);
                const near = magnitude >= THRESHOLDS.oblique ? [oblique(up(magnitude)), oblique(down(magnitude, 0, true)), italic(up(1)), italic(down(1, 0, true))] : [oblique(up(magnitude, magnitude)), oblique(down(magnitude, 0, true)), oblique(up(magnitude)), italic(down(1, 0, true)), italic(up(1))];
                return { stages: [...near, oblique(down(0), false), italic(down(0), false)], shear: angle === 0 ? Option.none() : Option.some(angle) };
            },
        });
        const widths = style.width <= THRESHOLDS.width ? [down(style.width), up(style.width)] : [up(style.width), down(style.width)];
        const weights = Match.value(style.weight).pipe(
            Match.when(
                (weight) => weight < THRESHOLDS.weight.min,
                (weight) => [down(weight), up(weight)],
            ),
            Match.when(
                (weight) => weight > THRESHOLDS.weight.max,
                (weight) => [up(weight), down(weight)],
            ),
            Match.orElse((weight) => [up(weight, THRESHOLDS.weight.max), down(weight), up(THRESHOLDS.weight.max)]),
        );
        return Array.map(this.families, (faces) => {
            const described = Array.map(faces, (face): Descriptor => {
                const axis = (tag: string) =>
                    Option.map(
                        Array.findFirst(face.axes, (entry) => entry.tag === tag),
                        Struct.pick(['min', 'max']),
                    );
                const italic = face.font.style(StyleTag.ITALIC) > 0;
                const lean = -face.metrics.italicAngle;
                return {
                    face,
                    width: Option.getOrElse(axis(AXES.width), () => ({ min: face.width, max: face.width })),
                    weight: Option.getOrElse(axis(AXES.weight), () => ({ min: face.weight, max: face.weight })),
                    italic: Option.orElse(axis(AXES.italic), () => (italic ? Option.some({ min: 1, max: 1 }) : Option.none())),
                    oblique: axis(AXES.slant).pipe(
                        Option.map(({ min, max }) => ({ min: -max, max: -min })),
                        Option.orElse(() => (italic ? Option.none() : Option.some({ min: lean, max: lean }))),
                    ),
                    lean,
                };
            });
            const sloped = narrow(narrow(described, widths.map(dimension('width'))).descriptors, stages);
            const { face, weight } = Array.headNonEmpty(narrow(sloped.descriptors, weights.map(dimension('weight'))).descriptors);
            return {
                face,
                synthesis: Face.Synthesis.make({
                    bold: style.synthesis.weight === 'auto' && style.weight >= THRESHOLDS.bold && weight.max < THRESHOLDS.bold,
                    slant: Option.filter(shear, () => !sloped.sloped && SHEARS[style.synthesis.style][style.slope._tag]),
                }),
            };
        });
    }
    runs(text: string, style: CharacterStyle, within: Span = Span.of(text)) {
        const matched = this.match(style);
        const first = Array.headNonEmpty(matched);
        const target = Option.map(style.sizeAdjust, ({ metric, value }) => ({ metric, aspect: Match.valueTags(value, { FromFont: () => first.face.aspect(metric), Number: ({ ratio }) => ratio }) }));
        return Array.match(
            resolve({ matched, text, emoji: style.emoji, within }).map(({ span, matched: choice }) => ({ span, matched: Option.getOrElse(choice, () => first) })),
            {
                onEmpty: Array.empty,
                onNonEmpty: (pieces) =>
                    Array.groupWith(pieces, (left, right) => left.matched === right.matched).map((group) => {
                        const { face, synthesis } = Array.headNonEmpty(group).matched;
                        return {
                            span: Span.make({ start: Array.headNonEmpty(group).span.start, end: Array.lastNonEmpty(group).span.end }),
                            face,
                            synthesis,
                            scale: Option.match(target, { onNone: () => 1, onSome: ({ metric, aspect }) => aspect / face.aspect(metric) }),
                        };
                    }),
            },
        );
    }
    missing(text: string, style: CharacterStyle) {
        return Array.dedupe(
            resolve({ matched: this.match(style), text, emoji: style.emoji, within: Span.of(text) })
                .filter(({ matched }) => Option.isNone(matched))
                .map(({ span }) => span.slice(text)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const up = (from: number, bound = Infinity, open = false): Search => ({ from, up: true, bound, open });
const down = (from: number, bound = -Infinity, open = false): Search => ({ from, up: false, bound, open });
const dimension =
    (key: 'width' | 'weight') =>
    (search: Search): Stage => ({ read: (descriptor) => Option.some(descriptor[key]), search, sloped: true });
const slanted =
    (key: 'italic' | 'oblique', sign: number, side: Option.Option<number> = Option.none()) =>
    (search: Search, sloped = true): Stage => ({
        read: (descriptor) =>
            descriptor[key].pipe(
                Option.filter(() => !Option.exists(side, (direction) => descriptor.lean * direction < 0)),
                Option.map(({ min, max }) => (sign > 0 ? { min, max } : { min: -max, max: -min })),
            ),
        search,
        sloped,
    });
const narrow = (descriptors: Array.NonEmptyReadonlyArray<Descriptor>, stages: readonly Stage[]) =>
    pipe(
        Array.findFirst(stages, (stage) =>
            pipe(
                descriptors.flatMap((descriptor) =>
                    stage.read(descriptor).pipe(
                        Option.flatMap(({ min, max }) => {
                            const { from, up: rising, bound, open } = stage.search;
                            const value = rising ? Math.max(from, min) : Math.min(from, max);
                            return Number.between(value, { minimum: Math.max(rising ? from : bound, min), maximum: Math.min(rising ? bound : from, max) }) && !(open && value === bound) ? Option.some(value) : Option.none();
                        }),
                        Option.toArray,
                    ),
                ),
                Array.match({ onEmpty: Option.none, onNonEmpty: (values) => Option.some({ stage, value: Array.min(values, stage.search.up ? Order.Number : Order.flip(Order.Number)) }) }),
            ),
        ),
        Option.match({
            onNone: () => ({ descriptors, sloped: true }),
            onSome: ({ stage, value }) => ({
                descriptors: Array.match(
                    descriptors.filter((descriptor) => Option.exists(stage.read(descriptor), ({ min, max }) => Number.between(value, { minimum: min, maximum: max }))),
                    { onEmpty: () => descriptors, onNonEmpty: (kept) => kept },
                ),
                sloped: stage.sloped,
            }),
        }),
    );
const resolve = ({ matched, text, emoji, within }: { readonly matched: Array.NonEmptyReadonlyArray<Matched>; readonly text: string; readonly emoji: CharacterStyle['emoji']; readonly within: Span }) => {
    const wanted = (unit: string) => {
        const point = unit.codePointAt(0) ?? 0;
        return CodePointSetData.emojiPresentationForChar(point) ? Option.some(PRESENTATIONS[emoji].presented) : Option.filter(PRESENTATIONS[emoji].pictographic, () => CodePointSetData.extendedPictographicForChar(point));
    };
    const covering = (unit: string) => {
        const points = Iterator.from(unit).toArray();
        const tiers: readonly ((face: Face) => boolean)[] = [
            ...wanted(unit).pipe(
                Option.map((presentation) => (face: Face) => face.covers(unit, presentation)),
                Option.toArray,
            ),
            (face) => face.covers(unit),
            ...Array.get(points, 1).pipe(
                Option.filter((selector) => CodePointSetData.variationSelectorForChar(selector.codePointAt(0) ?? 0)),
                Option.map(() => (face: Face) => face.covers(points.toSpliced(1, 1).join(''))),
                Option.toArray,
            ),
        ];
        return Array.findFirst(tiers, (covered) => Array.findFirst(matched, ({ face }) => covered(face)));
    };
    const piece = (span: Span, choice: Option.Option<Matched>) => ({ span, matched: choice, weak: UNRESOLVED.has(Script.forChar(text.codePointAt(span.start) ?? 0)) });
    const pieces = Span.graphemes(text, within).flatMap((span) =>
        Option.match(covering(span.slice(text)), {
            onSome: (choice) => [piece(span, Option.some(choice))],
            onNone: () => {
                const [, units] = Array.mapAccum(Iterator.from(span.slice(text)).toArray(), span.start, (at, point) => [at + point.length, Span.make({ start: at, end: at + point.length })] as const);
                const single = (unit: Span) => piece(unit, covering(unit.slice(text)));
                return Option.match(
                    Array.findFirst(units.slice(0, -1).toReversed(), (unit) => Option.map(covering(text.slice(span.start, unit.end)), (choice) => piece(Span.make({ start: span.start, end: unit.end }), Option.some(choice)))),
                    { onNone: () => units.map(single), onSome: (prefix) => [prefix, ...units.filter((unit) => unit.start >= prefix.span.end).map(single)] },
                );
            },
        }),
    );
    const [, following] = Array.mapAccum(pieces.toReversed(), Option.none<Matched>(), (next, current) => [current.weak ? next : Option.orElse(current.matched, () => next), next] as const);
    const [, resolved] = Array.mapAccum(Array.zip(pieces, following.toReversed()), Option.none<Matched>(), (previous, [current, next]) => {
        const unit = current.span.slice(text);
        const choice = current.weak
            ? Option.orElse(
                  Array.findFirst([previous, next].flatMap(Option.toArray), (neighbor) => neighbor.face.covers(unit, Option.getOrUndefined(wanted(unit)))),
                  () => current.matched,
              )
            : current.matched;
        return [Option.orElse(choice, () => previous), { span: current.span, matched: choice }] as const;
    });
    return resolved;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontStack };
