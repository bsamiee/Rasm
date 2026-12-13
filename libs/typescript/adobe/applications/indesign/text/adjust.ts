import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import type { Text, TextDefault, TextStyleRange } from 'adobe:indesign';
import { Array, Effect, flow, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import type { RequestPayloads } from '#/requests/payloads';
import { InDesign } from '#/scripting/application';
import { Properties } from '#/scripting/properties';
import { TextSettings } from '#/text/settings';

// --- [TYPES] ---------------------------------------------------------------------------

type Glyphs = ReturnType<typeof glyphsOf>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARK = /^\p{M}$/v;
const SEPARATOR = /^[\p{White_Space}\p{Default_Ignorable_Code_Point}]$/v;

// --- [MODELS] --------------------------------------------------------------------------

const encodeDeltas = Schema.encodeEffect(Schema.Struct({ kerning: TextSettings.thousandths, tracking: TextSettings.thousandths, baselineShift: Schema.Finite, marks: TextSettings.fields.character.fields.marks }));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GAPS]

const glyphsOf = ({ characters }: Pick<Text, 'characters'>) => {
    const laid = (at: number) =>
        Result.getSuccess(
            Result.try(() => {
                const character = characters.item(at);
                const { contents } = character;
                return { mark: Predicate.isString(contents) && MARK.test(contents), separator: !Predicate.isString(contents) || SEPARATOR.test(contents), extent: character.endHorizontalOffset - character.horizontalOffset } as const;
            }),
        );
    const read = new Map<number, ReturnType<typeof laid>>();
    return (at: number) => read.get(at) ?? read.set(at, at >= 0 && at < characters.length ? laid(at) : Option.none()).get(at) ?? Option.none();
};
const runStart = (glyphs: Glyphs, end: number, holds: Predicate.Predicate<Option.Option.Value<ReturnType<Glyphs>>>) => end - Array.unfold(end - 1, (at) => glyphs(at).pipe(Option.filter(holds), Option.as([at, at - 1] as const))).length;
const gap = (glyphs: Glyphs, boundary: number) =>
    Option.flatMap(glyphs(boundary - 1), (last) => {
        const marked = runStart(glyphs, boundary, Struct.get('mark'));
        const start = runStart(glyphs, marked - 1, ({ extent, separator }) => extent === 0 && !separator);
        const marks = Array.filter(Array.range(start, boundary - 1), (at) => Option.exists(glyphs(at), Struct.get('mark'))).length;
        return Match.value({ last, based: marked > 0, ltr: last.extent > 0, marks }).pipe(
            Match.when({ last: { separator: true } }, () => Option.some({ point: boundary, start: boundary - 1 })),
            Match.whenOr({ last: { extent: 0 } }, { based: false }, () => Option.none()),
            Match.whenOr({ ltr: true }, { marks: 0 }, () => Option.some({ point: start + 1, start })),
            Match.orElse(() => Option.none()),
        );
    });

// --- [WRITES]

const adjust = Effect.fn('adjust')(function* (target: Text | TextDefault, deltas: RequestPayloads['Adjust']['deltas']) {
    const { kerning = 0, tracking = 0, baselineShift = 0, marks = {} } = deltas;
    const [{ app }, encoded] = yield* Effect.all([InDesign, Effect.orDie(encodeDeltas({ kerning, tracking, baselineShift, marks: { x: 0, y: 0, ...marks } }))]);
    const sums = yield* Effect.try({
        try: () =>
            Array.map(
                InDesign.text(target) ? target.textStyleRanges.everyItem().getElements() : [target],
                (run: TextStyleRange | TextDefault) => [run, Record.filterMap({ tracking: encoded.tracking, baselineShift: encoded.baselineShift * run.pointSize, ...encoded.marks }, (amount, member) => (amount === 0 ? Result.failVoid : Result.succeed(run[member] + amount)))] as const,
            ),
        catch: ObjectModelError.refused(`style runs of ${target.toSpecifier()}`),
    });
    const kerned = yield* Effect.forEach(
        kerning === 0 ? [] : [target],
        Effect.fnUntraced(function* (text) {
            const range = yield* InDesign.text(text) ? Effect.succeed(text) : SearchError.of({ subject: 'text range', query: Option.some(text.toSpecifier()) });
            const refused = ObjectModelError.refused(`kerning after ${range.toSpecifier()}`);
            const end = yield* Effect.try({
                try: () => {
                    const last = range.insertionPoints.lastItem();
                    return { container: last.parent, index: last.index, glyphs: glyphsOf(last.parent) };
                },
                catch: refused,
            });
            const found = yield* Effect.fromOption(gap(end.glyphs, end.index), () => SearchError.of({ subject: 'kerned gap', query: Option.some(range.toSpecifier()) }));
            return yield* Effect.try({
                try: () => {
                    const points = end.container.insertionPoints;
                    const manual = app.translateKeyString('$ID/Manual');
                    const methods = points.everyItem().kerningMethod;
                    const carried = Array.unfold(found.start, (boundary) =>
                        Option.Do.pipe(
                            Option.bind('next', () => gap(end.glyphs, boundary)),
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
                    return [{ point: found.point, kerningValue: points.item(found.point).kerningValue + encoded.kerning }, ...carried].map(({ point, kerningValue }) => [points.item(point), { kerningValue }] as const);
                },
                catch: refused,
            });
        }),
    );
    return yield* InDesign.commit(`Adjust ${Struct.keys(deltas).join(', ')} of ${target.toSpecifier()}`, Effect.forEach([...sums, ...Array.flatten(kerned)], ([run, values]) => Effect.flatten(Properties.write(run, values))).pipe(Effect.map(flow(Array.flatten, Array.dedupe))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { adjust };
