import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import type { Text } from 'adobe:indesign';
import { Array, Effect, Iterable, Match, Option, Predicate, Result, Struct } from 'effect';
import { InDesign } from '#/application';

// --- [VALUES] --------------------------------------------------------------------------

const MARK = /^\p{M}$/v;
const SEPARATOR = /^[\p{Default_Ignorable_Code_Point}\p{White_Space}]$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Glyphs = ReturnType<typeof glyphsOf>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const planKerning = Effect.fnUntraced(function* (range: Text, thousandths: number) {
    const { app } = yield* InDesign;
    const refusal = ObjectModelError.refused(`kerning after ${range.toSpecifier()}`);
    const end = yield* Effect.try({
        try: () => {
            const last = range.insertionPoints.lastItem();
            return { container: last.parent, index: last.index, glyphs: glyphsOf(last.parent) };
        },
        catch: refusal,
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
        catch: refusal,
    });
});

const glyphsOf = ({ characters }: Pick<Text, 'characters'>) => {
    const measureGlyph = (index: number) =>
        Result.getSuccess(
            Result.try(() => {
                const character = characters.item(index);
                const { contents } = character;
                return { mark: Predicate.isString(contents) && MARK.test(contents), separator: !Predicate.isString(contents) || SEPARATOR.test(contents), advance: character.endHorizontalOffset - character.horizontalOffset } as const;
            }),
        );
    const measured: Partial<Record<number, ReturnType<typeof measureGlyph>>> = {};
    return (index: number) => (measured[index] ??= index >= 0 && index < characters.length ? measureGlyph(index) : Option.none());
};

const findGap = (glyphs: Glyphs, boundary: number) =>
    Option.flatMap(glyphs(boundary - 1), (last) => {
        const marksStart = findRunStart(glyphs, boundary, Struct.get('mark'));
        const start = findRunStart(glyphs, marksStart - 1, ({ advance, separator }) => advance === 0 && !separator);
        const marks = Iterable.some(Iterable.range(start, boundary - 1), (index) => Option.exists(glyphs(index), Struct.get('mark')));
        return Match.value({ last, hasBase: marksStart > 0, ltr: last.advance > 0, marks }).pipe(
            Match.when({ last: { separator: true } }, () => Option.some({ point: boundary, start: boundary - 1 })),
            Match.whenOr({ last: { advance: 0 } }, { hasBase: false }, () => Option.none()),
            Match.whenOr({ ltr: true }, { marks: false }, () => Option.some({ point: start + 1, start })),
            Match.orElse(() => Option.none()),
        );
    });

const findRunStart = (glyphs: Glyphs, end: number, matches: Predicate.Predicate<Option.Option.Value<ReturnType<Glyphs>>>) =>
    end -
    Iterable.size(
        Iterable.takeWhile(
            Iterable.makeBy((offset) => glyphs(end - 1 - offset)),
            Option.exists(matches),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { planKerning };
