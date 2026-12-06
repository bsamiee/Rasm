import { Format } from '@rasm/format/format';
import { HostError } from '@rasm/object-model/host-error';
import { Unmatched } from '@rasm/search/unmatched';
import type { Text, TextDefault, TextStyleRange } from 'adobe:indesign';
import { Array, Effect, flow, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { write } from '#/scripting/properties';
import type { KerningDeltas, KernRow, Run } from '#/text/records.shared';
import { textRange } from '#/text/runs';
import { TextSettings } from '#/text/settings';

// --- [TYPES] ---------------------------------------------------------------------------

interface Glyph {
    readonly mark: boolean;
    readonly separator: boolean;
    readonly extent: number;
}
type Glyphs = (at: number) => Option.Option<Glyph>;
type Gap = Option.Option.Value<ReturnType<typeof gap>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARK = /^\p{M}$/v;
const SEPARATOR = /^[\p{White_Space}\p{Default_Ignorable_Code_Point}]$/v;
const FORMAT = new Format({ locales: 'en' });

// --- [MODELS] --------------------------------------------------------------------------

const Deltas = Schema.Struct({ kerning: TextSettings.thousandths, tracking: TextSettings.thousandths, baselineShift: Schema.Finite, marks: TextSettings.fields.marks });
const Kerned = Schema.Array(Schema.Struct({ index: Schema.Int, length: Schema.Int, kerning: TextSettings.thousandths, baselineShift: Schema.Finite }));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GAPS]

const glyphsOf = ({ characters }: Pick<Text, 'characters'>): Glyphs => {
    const read = new Map<number, Option.Option<Glyph>>();
    const laid = (at: number) =>
        Result.getSuccess(
            Result.try(() => {
                const character = characters.item(at);
                const { contents } = character;
                return { mark: Predicate.isString(contents) && MARK.test(contents), separator: !Predicate.isString(contents) || SEPARATOR.test(contents), extent: character.endHorizontalOffset - character.horizontalOffset };
            }),
        );
    return (at) => read.get(at) ?? read.set(at, at >= 0 && at < characters.length ? laid(at) : Option.none()).get(at) ?? Option.none();
};
const runStart = (glyphs: Glyphs, end: number, holds: Predicate.Predicate<Glyph>) => end - Array.unfold(end - 1, (at) => glyphs(at).pipe(Option.filter(holds), Option.as([at, at - 1] as const))).length;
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
const automaticAt =
    ({ insertionPoints }: Pick<Text, 'insertionPoints'>, methods: readonly string[], manual: string) =>
    (at: number) =>
        Option.liftPredicate(at, (point) => methods[point] !== manual).pipe(
            Option.flatMap((point) => Result.getSuccess(Result.try(() => insertionPoints.item(point).kerningValue))),
            Option.filter((amount) => amount !== 0),
        );
const carried = (glyphs: Glyphs, gaps: readonly Gap[], automatic: (at: number) => Option.Option<number>) => {
    const written = new Set(Array.map(gaps, Struct.get('point')));
    return Array.dedupeWith(
        gaps.flatMap(({ start }) =>
            Array.unfold(start, (boundary) =>
                Option.Do.pipe(
                    Option.bind('next', () => gap(glyphs, boundary)),
                    Option.filter(({ next }) => !written.has(next.point)),
                    Option.bind('kerning', ({ next }) => automatic(next.point)),
                    Option.map(({ next, kerning }) => [{ point: next.point, kerning }, next.start] as const),
                ),
            ),
        ),
        (left, right) => left.point === right.point,
    );
};

// --- [WRITES]

const kerningMethod = (method: 'Manual' | 'Metrics') => InDesign.use(({ app }) => Effect.try({ try: () => app.translateKeyString(`$ID/${method}`), catch: HostError.refused(`$ID/${method}`) }));
const nudged = Effect.fnUntraced(function* (range: Text, manual: string, delta: number) {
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
            const points = end.container.insertionPoints;
            const automatic = automaticAt(end.container, points.everyItem().kerningMethod, manual);
            return [{ point: found.point, kerning: points.item(found.point).kerningValue + delta }, ...carried(end.glyphs, [found], automatic)].map(({ point, kerning }) => [points.item(point), { kerningValue: kerning }] as const);
        },
        catch: refused,
    });
});
const adjust = Effect.fn('adjust')(function* (target: Text | TextDefault, deltas: typeof KerningDeltas.Type) {
    const { kerning = 0, tracking = 0, baselineShift = 0, marks = {} } = deltas;
    const [{ text }, manual, encoded] = yield* Effect.all([InDesign, kerningMethod('Manual'), Effect.orDie(Schema.encodeEffect(Deltas)({ kerning, tracking, baselineShift, marks: { x: 0, y: 0, ...marks } }))]);
    const kerned = kerning === 0 ? [] : yield* Effect.flatMap(textRange(target), (range) => nudged(range, manual, encoded.kerning));
    const sumDeltas = (run: TextStyleRange | TextDefault) => Record.filterMap({ tracking: encoded.tracking, baselineShift: encoded.baselineShift * run.pointSize, ...encoded.marks }, (amount, member) => (amount === 0 ? Result.failVoid : Result.succeed(run[member] + amount)));
    const sums = yield* Effect.try({ try: () => Array.map(text(target) ? target.textStyleRanges.everyItem().getElements() : [target], (run) => [run, sumDeltas(run)] as const), catch: HostError.refused(`style runs of ${target.toSpecifier()}`) });
    return yield* InDesign.commit(`Adjust ${Struct.keys(deltas).join(', ')} of ${target.toSpecifier()}`, Effect.forEach([...sums, ...kerned], ([run, values]) => Effect.flatten(write(run, values))).pipe(Effect.map(flow(Array.flatten, Array.dedupe))));
});
const kern = Effect.fn('kern')(function* (text: Text, restore: Option.Option<typeof Run.Type>, kerns: readonly (typeof KernRow.Type)[]) {
    const [manual, metrics, rows] = yield* Effect.all([kerningMethod('Manual'), kerningMethod('Metrics'), Effect.orDie(Schema.encodeEffect(Kerned)(kerns))]);
    const refused = HostError.refused(`insertion points of ${text.toSpecifier()}`);
    const count = yield* Effect.try({ try: () => text.insertionPoints.length, catch: refused });
    const outOfRange = [...Option.toArray(restore), ...rows].filter(({ index, length }) => index + length >= count);
    yield* Array.isReadonlyArrayEmpty(outOfRange) ? Effect.void : Unmatched.of({ subject: `run in characters 0 to ${count - 2}`, query: Option.some(outOfRange.map(({ index, length }) => `${index} to ${index + length - 1}`).join(', ')) });
    const characters = ({ index, length }: typeof Run.Type) => text.characters.itemByRange(index, index + length - 1);
    const restored = Option.match(restore, { onNone: () => Effect.void, onSome: (run) => Effect.flatMap(Effect.try({ try: () => characters(run).getElements(), catch: refused }), Effect.forEach(flow(write({ kerningMethod: metrics }), Effect.flatten), { discard: true })) });
    const kerned = Effect.try({
        try: () => {
            const first = text.insertionPoints.firstItem();
            const offset = first.index;
            const container = first.parent;
            const glyphs = glyphsOf(container);
            const points = container.insertionPoints;
            const methods = points.everyItem().kerningMethod;
            const kept = rows.flatMap((row) => gap(glyphs, offset + row.index).pipe(Option.map(Struct.assign(row)), Option.toArray)).filter(({ point }) => methods[point] !== manual || points.item(point).kerningValue === 0);
            const written = [...kept, ...carried(glyphs, kept, automaticAt(container, methods, manual))].map(({ point, kerning }) => [points.item(point), { kerningValue: kerning }] as const);
            const shifts = kept.filter(({ baselineShift }) => baselineShift !== 0).flatMap((row) => Array.map(characters(row).getElements(), (character) => [character, { baselineShift: row.baselineShift * character.pointSize }] as const));
            return { kept: kept.length, members: [...written, ...shifts] };
        },
        catch: refused,
    }).pipe(
        Effect.tap(({ members }) => Effect.forEach(members, ([target, values]) => Effect.flatten(write(target, values)), { discard: true })),
        Effect.map(Struct.get('kept')),
    );
    const label = `${Option.isSome(restore) ? 'Restore metrics kerning, kern' : 'Kern'} ${FORMAT.count(kerns.length, { one: 'run', other: 'runs' })} of ${text.toSpecifier()}`;
    return yield* InDesign.commit(label, Effect.andThen(restored, kerned));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { adjust, kern };
