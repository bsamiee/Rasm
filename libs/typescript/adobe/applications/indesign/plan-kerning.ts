import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import type { Text } from 'adobe:indesign';
import { Array, Effect, Match, Option, Predicate, Result, Struct } from 'effect';
import { InDesign } from '#/application';

// --- [VALUES] --------------------------------------------------------------------------

const MARK = /^\p{M}$/v;
const SEPARATOR = /^[\p{Default_Ignorable_Code_Point}\p{White_Space}]$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Glyphs = ReturnType<typeof glyphsOf>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const glyphsOf = ({ characters }: Pick<Text, 'characters'>) => {
    const measureGlyph = (at: number) =>
        Result.getSuccess(
            Result.try(() => {
                const character = characters.item(at);
                const { contents } = character;
                return { mark: Predicate.isString(contents) && MARK.test(contents), separator: !Predicate.isString(contents) || SEPARATOR.test(contents), advance: character.endHorizontalOffset - character.horizontalOffset } as const;
            }),
        );
    const measured: Partial<Record<number, ReturnType<typeof measureGlyph>>> = {};
    return (at: number) => (measured[at] ??= at >= 0 && at < characters.length ? measureGlyph(at) : Option.none());
};
const findRunStart = (glyphs: Glyphs, end: number, holds: Predicate.Predicate<Option.Option.Value<ReturnType<Glyphs>>>) => end - Array.unfold(end - 1, (at) => glyphs(at).pipe(Option.filter(holds), Option.as([at, at - 1] as const))).length;
const findGap = (glyphs: Glyphs, boundary: number) =>
    Option.flatMap(glyphs(boundary - 1), (last) => {
        const marked = findRunStart(glyphs, boundary, Struct.get('mark'));
        const start = findRunStart(glyphs, marked - 1, ({ advance, separator }) => advance === 0 && !separator);
        const marks = Array.filter(Array.range(start, boundary - 1), (at) => Option.exists(glyphs(at), Struct.get('mark'))).length;
        return Match.value({ last, hasBase: marked > 0, ltr: last.advance > 0, marks }).pipe(
            Match.when({ last: { separator: true } }, () => Option.some({ point: boundary, start: boundary - 1 })),
            Match.whenOr({ last: { advance: 0 } }, { hasBase: false }, () => Option.none()),
            Match.whenOr({ ltr: true }, { marks: 0 }, () => Option.some({ point: start + 1, start })),
            Match.orElse(() => Option.none()),
        );
    });

const planKerning = Effect.fnUntraced(function* (range: Text, thousandths: number) {
    const { app } = yield* InDesign;
    const refused = ObjectModelError.refused(`kerning after ${range.toSpecifier()}`);
    const end = yield* Effect.try({
        try: () => {
            const last = range.insertionPoints.lastItem();
            return { container: last.parent, index: last.index, glyphs: glyphsOf(last.parent) };
        },
        catch: refused,
    });
    const gap = yield* Effect.fromOption(findGap(end.glyphs, end.index), () => SearchError.from({ _tag: 'Missing' }, 'kerned gap', { query: range.toSpecifier() })());
    return yield* Effect.try({
        try: () => {
            const points = end.container.insertionPoints;
            const manual = app.translateKeyString('$ID/Manual');
            const methods = points.everyItem().kerningMethod;
            const inherited = Array.unfold(gap.start, (boundary) =>
                Option.Do.pipe(
                    Option.bind('next', () => findGap(end.glyphs, boundary)),
                    Option.filter(({ next }) => methods[next.point] !== manual),
                    Option.bind('kerningValue', ({ next }) =>
                        Result.try(() => points.item(next.point).kerningValue).pipe(
                            Result.getSuccess,
                            Option.filter((value) => value !== 0),
                        ),
                    ),
                    Option.map(({ next, kerningValue }) => [{ point: next.point, kerningValue }, next.start] as const),
                ),
            );
            return [{ point: gap.point, kerningValue: points.item(gap.point).kerningValue + thousandths }, ...inherited].map(({ point, kerningValue }) => [points.item(point), { kerningValue }] as const);
        },
        catch: refused,
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { planKerning };
