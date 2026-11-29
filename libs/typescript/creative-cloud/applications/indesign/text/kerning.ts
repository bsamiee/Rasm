import { Unmatched } from '@rasm/matching';
import { HostError } from '@rasm/object-model/host-object';
import type { InsertionPoint, Text, TextDefault, TextStyleRange } from 'adobe:indesign';
import { Array, Effect, flow, Option, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { write } from '#/scripting/properties';
import type { KerningDeltas, KernRow, Run } from '#/text/records';
import { textRange } from '#/text/runs';
import { TextSettings, thousandths } from '#/text/settings';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARK = /^\p{M}+$/v;
const PLURAL = new Intl.PluralRules('en');

// --- [MODELS] --------------------------------------------------------------------------

const Deltas = Schema.Struct({ kerning: thousandths, tracking: thousandths, baselineShift: Schema.Finite, marks: TextSettings.fields.marks });
const Kerned = Schema.Array(Schema.Struct({ index: Schema.Int, length: Schema.Int, kerning: thousandths, baselineShift: Schema.Finite }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const kerningMethod = (method: 'Manual' | 'Metrics') => InDesign.use(({ app }) => Effect.try({ try: () => app.translateKeyString(`$ID/${method}`), catch: HostError.refused(`$ID/${method}`) }));
const pointAfterBase = (text: Text) =>
    Effect.try({
        try: () => {
            const last = text.insertionPoints.lastItem();
            const container = last.parent;
            const marks = Array.unfold(last.index - 1, (index) => (index >= 0 && MARK.test(container.characters.item(index).contents.toString()) ? Option.some([index, index - 1] as const) : Option.none()));
            return last.index > marks.length ? Option.some(container.insertionPoints.item(last.index - marks.length)) : Option.none();
        },
        catch: HostError.refused(`base letter before ${text.toSpecifier()}`),
    }).pipe(Effect.flatMap(Effect.fromOption(() => Unmatched.of({ subject: 'base letter', query: Option.some(text.toSpecifier()) }))));
const adjust = Effect.fn('adjust')(function* (target: Text | TextDefault, deltas: typeof KerningDeltas.Type) {
    const { kerning = 0, tracking = 0, baselineShift = 0, marks = {} } = deltas;
    const [{ text }, manual, encoded] = yield* Effect.all([InDesign, kerningMethod('Manual'), Effect.orDie(Schema.encodeEffect(Deltas)({ kerning, tracking, baselineShift, marks: { x: 0, y: 0, ...marks } }))]);
    const points: readonly InsertionPoint[] = kerning === 0 ? [] : [yield* Effect.flatMap(textRange(target), pointAfterBase)];
    const sumDeltas = (run: TextStyleRange | TextDefault) => Record.filterMap({ tracking: encoded.tracking, baselineShift: encoded.baselineShift * run.pointSize, ...encoded.marks }, (amount, member) => (amount === 0 ? Result.failVoid : Result.succeed(run[member] + amount)));
    const sums = yield* Effect.try({ try: () => Array.map(text(target) ? target.textStyleRanges.everyItem().getElements() : [target], (run) => [run, sumDeltas(run)] as const), catch: HostError.refused(`style runs of ${target.toSpecifier()}`) });
    const kerned = yield* Effect.try({ try: () => Array.map(points, (point) => [point, { kerningValue: (point.kerningMethod === manual ? point.kerningValue : 0) + encoded.kerning }] as const), catch: HostError.refused(`kerning of ${target.toSpecifier()}`) });
    return yield* InDesign.commit(`Adjust ${Struct.keys(deltas).join(', ')} of ${target.toSpecifier()}`, Effect.forEach([...sums, ...kerned], ([run, values]) => Effect.flatten(write(run, values))).pipe(Effect.map(flow(Array.flatten, Array.dedupe))));
});
const kern = Effect.fn('kern')(function* (text: Text, restore: Option.Option<typeof Run.Type>, kerns: readonly (typeof KernRow.Type)[]) {
    const [manual, metrics, rows] = yield* Effect.all([kerningMethod('Manual'), kerningMethod('Metrics'), Effect.orDie(Schema.encodeEffect(Kerned)(kerns))]);
    const refused = HostError.refused(`insertion points of ${text.toSpecifier()}`);
    const count = yield* Effect.try({ try: () => text.insertionPoints.length, catch: refused });
    const outOfRange = [...Option.toArray(restore), ...rows].filter(({ index, length }) => index + length >= count);
    yield* Array.isReadonlyArrayEmpty(outOfRange) ? Effect.void : Unmatched.of({ subject: `run in characters 0 to ${count - 2}`, query: Option.some(outOfRange.map(({ index, length }) => `${index} to ${index + length - 1}`).join(', ')) });
    const characters = ({ index, length }: typeof Run.Type) => text.characters.itemByRange(index, index + length - 1);
    const restored = Effect.transposeOption(Option.map(restore, (run) => Effect.flatMap(Effect.try({ try: () => characters(run).getElements(), catch: refused }), Effect.forEach(flow(write({ kerningMethod: metrics }), Effect.flatten), { discard: true }))));
    const kerned = Effect.try({
        try: () => {
            const methods = text.insertionPoints.everyItem().kerningMethod;
            const kept = rows.filter(({ index }) => methods[index] !== manual || text.insertionPoints.item(index).kerningValue === 0);
            const points = kept.filter(({ kerning }) => kerning !== 0).map(({ index, kerning }) => [text.insertionPoints.item(index), { kerningValue: kerning }] as const);
            const shifts = kept.filter(({ baselineShift }) => baselineShift !== 0).flatMap((row) => Array.map(characters(row).getElements(), (character) => [character, { baselineShift: row.baselineShift * character.pointSize }] as const));
            return { kept: kept.length, members: [...points, ...shifts] };
        },
        catch: refused,
    }).pipe(
        Effect.tap(({ members }) => Effect.forEach(members, ([target, values]) => Effect.flatten(write(target, values)), { discard: true })),
        Effect.map(Struct.get('kept')),
    );
    const runs: Readonly<Partial<Record<Intl.LDMLPluralRule, string>>> & { readonly other: string } = { one: 'run', other: 'runs' };
    const label = `${Option.isSome(restore) ? 'Restore metrics kerning, kern' : 'Kern'} ${kerns.length} ${runs[PLURAL.select(kerns.length)] ?? runs.other} of ${text.toSpecifier()}`;
    return yield* InDesign.commit(label, Effect.andThen(restored, kerned));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { adjust, kern };
