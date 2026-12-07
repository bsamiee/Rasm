import { HostError } from '@rasm/object-model/host-error';
import { Unmatched } from '@rasm/search/errors';
import type { Text, TextDefault, TextStyleRange } from 'adobe:indesign';
import { Array, Effect, flow, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { write } from '#/scripting/properties';
import type { KerningDeltas } from '#/text/records.shared';
import { textRange } from '#/text/runs';
import { TextSettings } from '#/text/settings';

// --- [TYPES] ---------------------------------------------------------------------------

type Glyphs = ReturnType<typeof glyphsOf>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARK = /^\p{M}$/v;
const SEPARATOR = /^[\p{White_Space}\p{Default_Ignorable_Code_Point}]$/v;

// --- [MODELS] --------------------------------------------------------------------------

const Deltas = Schema.Struct({ kerning: TextSettings.thousandths, tracking: TextSettings.thousandths, baselineShift: Schema.Finite, marks: TextSettings.fields.marks });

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

const nudged = Effect.fnUntraced(function* (range: Text, delta: number) {
    const { app } = yield* InDesign;
    const refused = HostError.refused(`kerning after ${range.toSpecifier()}`);
    const end = yield* Effect.try({
        try: () => {
            const last = range.insertionPoints.lastItem();
            const container = last.parent;
            return { container, index: last.index, glyphs: glyphsOf(container) };
        },
        catch: refused,
    });
    const found = yield* Effect.fromOption(gap(end.glyphs, end.index), () => Unmatched.of({ subject: 'kerned gap', query: Option.some(range.toSpecifier()) }));
    return yield* Effect.try({
        try: () => {
            const [points, manual] = [end.container.insertionPoints, app.translateKeyString('$ID/Manual')];
            const methods = points.everyItem().kerningMethod;
            const carried = Array.unfold(found.start, (boundary) =>
                Option.Do.pipe(
                    Option.bind('next', () => gap(end.glyphs, boundary)),
                    Option.filter(({ next }) => methods[next.point] !== manual),
                    Option.bind('kerning', ({ next }) =>
                        Result.try(() => points.item(next.point).kerningValue).pipe(
                            Result.getSuccess,
                            Option.filter((amount) => amount !== 0),
                        ),
                    ),
                    Option.map(({ next, kerning }) => [{ point: next.point, kerning }, next.start] as const),
                ),
            );
            return [{ point: found.point, kerning: points.item(found.point).kerningValue + delta }, ...carried].map(({ point, kerning }) => [points.item(point), { kerningValue: kerning }] as const);
        },
        catch: refused,
    });
});
const adjust = Effect.fn('adjust')(function* (target: Text | TextDefault, deltas: typeof KerningDeltas.Type) {
    const { kerning = 0, tracking = 0, baselineShift = 0, marks = {} } = deltas;
    const [{ text }, encoded] = yield* Effect.all([InDesign, Effect.orDie(Schema.encodeEffect(Deltas)({ kerning, tracking, baselineShift, marks: { x: 0, y: 0, ...marks } }))]);
    const kerned = kerning === 0 ? [] : yield* Effect.flatMap(textRange(target), (range) => nudged(range, encoded.kerning));
    const sumDeltas = (run: TextStyleRange | TextDefault) => Record.filterMap({ tracking: encoded.tracking, baselineShift: encoded.baselineShift * run.pointSize, ...encoded.marks }, (amount, member) => (amount === 0 ? Result.failVoid : Result.succeed(run[member] + amount)));
    const sums = yield* Effect.try({ try: () => Array.map(text(target) ? target.textStyleRanges.everyItem().getElements() : [target], (run) => [run, sumDeltas(run)] as const), catch: HostError.refused(`style runs of ${target.toSpecifier()}`) });
    return yield* InDesign.commit(`Adjust ${Struct.keys(deltas).join(', ')} of ${target.toSpecifier()}`, Effect.forEach([...sums, ...kerned], ([run, values]) => Effect.flatten(write(run, values))).pipe(Effect.map(flow(Array.flatten, Array.dedupe))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { adjust };
