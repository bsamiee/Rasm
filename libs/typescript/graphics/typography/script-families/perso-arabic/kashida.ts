import { Array, Equal, Function, flow, Match, Number, Option, Order, Predicate, Record, Struct } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { JoiningGroup } from 'icu';
import type { Measured } from '#/composition/justification';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import type { JustificationBehavior } from '#/script-families/behavior';
import { joiningGroups, joins } from '#/script-families/perso-arabic/joining';
import { Kashida } from '#/script-families/perso-arabic/style';
import { ScriptFamily } from '#/script-families/script-family';
import { Profile } from '#/shaping/profile';
import { Span } from '#/shaping/segmentation';
import { ShapedText } from '#/shaping/shaped-text';
import type { TextStyle } from '#/style/text';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TATWEEL = 0x6_40;
const BEH = 0x6_28;
const MECHANISM = 'kashida';
const BY_RANK = Order.Struct({ rank: Order.Number, cluster: Order.flip(Order.Number) });
const SAFE_TO_INSERT = new WeakMap<ShapedText, Map<number, boolean>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FACE]

const tatweelAdvance = (face: Face) => Array.findFirst([...Option.getOrElse(Record.get(face.extenders, 'arab'), Array.empty<number>).map((glyph) => face.em(face.font.glyphHAdvance(glyph))), ...Option.toArray(face.advance(TATWEEL))], Number.isGreaterThan(0));
const nuqtaWidth = (face: Face) => {
    const widths = Option.map(face.glyph(BEH), (glyph) =>
        Profile.outline(face.font.glyphToJson(glyph))
            .map((contour) => contour.flat().map(Struct.get('x')))
            .map((xs) => Math.max(...xs) - Math.min(...xs))
            .filter(Number.isGreaterThan(0)),
    );
    return Option.map(Option.flatMap(widths, Option.liftPredicate(Array.isArrayNonEmpty)), flow(Array.min(Order.Number), face.em));
};
const drawsKashida = (face: Face, text: string) => {
    const families = Span.words(text).map((word) => ScriptFamily.of(word.slice(text)));
    return Option.isSome(tatweelAdvance(face)) || face.layout.substitutions.has(Layout.justificationAlternates) || (Array.isReadonlyArrayNonEmpty(families) && families.every((family) => Option.contains(family, 'latin')));
};

// --- [PLACES]

const candidates = (text: string, join: Span, rows: Option.Option.Value<ReturnType<typeof elongationOf>>['places']) => {
    const within = (groups: (typeof rows)[number]['before']) => (group: JoiningGroup) => Option.match(groups, { onNone: Function.constTrue, onSome: ({ groups: listed, except }) => listed.includes(group.value) !== except });
    const follows = (next: (typeof rows)[number]['next'], letter: Option.Option<JoiningGroup>) => Option.match(next, { onNone: Function.constTrue, onSome: Match.valueTags({ End: () => Option.isNone(letter), Letter: ({ groups }) => Option.exists(letter, within(groups)) }) });
    const letters = joiningGroups(join.slice(text));
    return Array.getSomes(
        Array.window(letters, 2).map(([before, after], at) => {
            const next = Option.map(Array.get(letters, at + 2), Struct.get('group'));
            const row = Array.findFirst(rows, (each) => within(each.before)(before.group) && within(each.after)(after.group) && follows(each.next, next));
            return Option.map(row, ({ rank }) => ({ cluster: join.start + after.offset, rank }));
        }),
    );
};
const kashidaPlaces = (text: string, rows: Parameters<typeof candidates>[2], allowed: (cluster: number, word: Span) => boolean) =>
    Span.words(text)
        .flatMap((word) =>
            Option.toArray(
                Array.findFirst(
                    joins(text, word)
                        .flatMap((join) => candidates(text, join, rows))
                        .toSorted(BY_RANK),
                    ({ cluster }) => allowed(cluster, word),
                ),
            ),
        )
        .toSorted(BY_RANK);

// --- [ELONGATION]

const elongationOf = (settings: Pick<TextStyle, 'kashida'>) => Option.liftPredicate(settings.kashida, Kashida.elongated);
const lengthen = (run: Measured['run'], chosen: readonly number[], tatweels: number) => {
    const shifted = (offset: number, precedes: (cluster: number, offset: number) => boolean) => offset + tatweels * chosen.filter((cluster) => precedes(cluster, offset)).length;
    const text = chosen.reduceRight((inserting, cluster) => `${inserting.slice(0, cluster)}${String.fromCodePoint(TATWEEL).repeat(tatweels)}${inserting.slice(cluster)}`, run.text);
    const features = run.features.map(({ tag, value, start, end }) => new Feature(tag, value, shifted(start, Number.isLessThanOrEqualTo), Math.min(shifted(end, Number.isLessThan), Feature.GLOBAL_END)));
    const kerns = run.kerns.map(({ index, length, ...row }) => ({ ...row, index: shifted(index, Number.isLessThanOrEqualTo), length: shifted(index + length, Number.isLessThan) - shifted(index, Number.isLessThanOrEqualTo) }));
    return { shifted, run: { ...run, text, item: Option.map(run.item, ({ start, end }) => Span.make({ start: shifted(start, Number.isLessThanOrEqualTo), end: shifted(end, Number.isLessThan) })), features, kerns } };
};
const insert = (measured: Measured, chosen: readonly number[], tatweels: number, scale: number): Measured => {
    const { shifted, run } = lengthen(measured.run, chosen, tatweels);
    const scales = [...measured.scales.entries().map(([cluster, ratio]) => [shifted(cluster, Number.isLessThanOrEqualTo), ratio] as const), ...chosen.flatMap((cluster) => Array.makeBy(tatweels, (index) => [shifted(cluster, Number.isLessThan) + index, scale] as const))];
    const elongated = measured.reshaped(run, new Map(scales));
    return elongated.gained(MECHANISM, elongated.shaped.advance - measured.shaped.advance);
};
const eligible = (measured: Measured, rows: Parameters<typeof kashidaPlaces>[1], stretched: boolean, stage: (typeof rows)[number]['stage']) => {
    const { face, settings, run, shaped } = measured;
    const clusters = new Set(shaped.glyphs.map(Struct.get('cluster')));
    const alternated = new Set(shaped.glyphs.filter((glyph) => stretched && face.layout.covers(Layout.justificationAlternates, glyph.glyph)).map(Struct.get('cluster')));
    const safe = SAFE_TO_INSERT.getOrInsertComputed(
        shaped,
        () =>
            new Map(
                ShapedText.of(face, { ...run, flags: Array.union(run.flags, ['PRODUCE_SAFE_TO_INSERT_TATWEEL' as const]) }, settings)
                    .glyphs.filter(({ flags }) => flags.includes('SAFE_TO_INSERT_TATWEEL'))
                    .map(({ cluster }) => [cluster, true] as const),
            ),
    );
    const forms = (shaping: Measured['run'], word: Span) => ShapedText.of(face, { ...shaping, item: Option.some(word) }, settings).glyphs.map(Struct.omit(['flags']));
    return kashidaPlaces(
        shaped.text,
        rows.filter((row) => row.stage === stage),
        (cluster, word) =>
            clusters.has(cluster) &&
            (alternated.has(cluster) ||
                safe.getOrInsertComputed(cluster, () =>
                    Equal.equals(
                        forms(run, word),
                        forms(lengthen(run, [cluster], 1).run, Span.make({ start: word.start, end: word.end + 1 }))
                            .filter((glyph) => glyph.cluster !== cluster)
                            .map((glyph) => ({ ...glyph, cluster: glyph.cluster > cluster ? glyph.cluster - 1 : glyph.cluster })),
                    ),
                )),
    );
};
const reach = (measured: Measured, rows: Parameters<typeof eligible>[1], stretched: boolean, rank: number) =>
    eligible(measured, rows, stretched, 'line')
        .filter((place) => place.rank === rank)
        .map(Struct.get('cluster'));
const solve = ({ lower, upper, limit }: Option.Option.Value<ReturnType<typeof elongationOf>>, count: number, room: Option.Option<number>) => {
    const most = Math.min(count, Option.getOrElse(limit, Function.constant(count)));
    const fitted = Option.match(room, {
        onNone: () => ({ count: most, length: lower }),
        onSome: (available) => {
            const fitting = Math.min(most, Math.floor(available / lower), Math.ceil(available / upper));
            return { count: fitting, length: Number.clamp(available / fitting, { minimum: lower, maximum: upper }) };
        },
    });
    return Option.liftPredicate(fitted, (solution) => solution.count > 0);
};
const elongate = (measured: Measured, elongation: Parameters<typeof solve>[0], clusters: readonly number[], room: Option.Option<number>) =>
    Option.gen(function* () {
        const [dot, extender] = yield* Option.all([nuqtaWidth(measured.face), tatweelAdvance(measured.face)]);
        const available = Option.map(room, (em) => Math.max(0, em) / dot);
        const { count, length } = yield* solve(elongation, clusters.length, available);
        const span = length * dot;
        const tatweels = yield* Option.liftPredicate(elongation.fractional ? Math.ceil(span / extender) : Math.floor(span / extender), Number.isGreaterThan(0));
        return insert(measured, Array.sort(Array.take(clusters, count), Order.Number), tatweels, elongation.fractional ? span / (tatweels * extender) : 1);
    }).pipe(Option.getOrElse(() => measured));
const probe = (current: Measured, cluster: number, left: number) => {
    const values = Option.toArray(Array.findFirst(current.shaped.glyphs, (each) => each.cluster === cluster)).flatMap(({ glyph }) => current.face.layout.variants(Layout.justificationAlternates, glyph));
    const probes = Array.getSomes(values.map((_, index) => Option.map(current.featured(new Feature(Layout.justificationAlternates, index + 1, cluster, cluster + 1), left), ({ next, gain }) => next.gained(MECHANISM, gain))));
    return Option.getOrElse(Option.map(Option.liftPredicate(probes, Array.isArrayNonEmpty), Array.max(Order.mapInput(Order.Number, (measured: Measured) => measured.addedWidth(MECHANISM)))), () => current);
};

// --- [JUSTIFICATION]

const kashidaPrepared = (measured: Measured) =>
    Option.match(elongationOf(measured.settings), {
        onNone: () => measured,
        onSome: (elongation) => elongate(measured, elongation, eligible(measured, elongation.places, false, 'text').map(Struct.get('cluster')), Option.none()),
    });
const kashidaRanks = (settings: Pick<TextStyle, 'kashida'>) => Option.match(elongationOf(settings), { onNone: Array.empty<number>, onSome: ({ places }) => places.map(Struct.get('rank')) });
const kashidaMechanisms = (measured: Measured, rank: number) =>
    Option.toArray(Option.all([elongationOf(measured.settings), nuqtaWidth(measured.face)])).map(([elongation, nuqta]) => {
        const stretched = Predicate.isTagged(elongation, 'Stretched');
        return {
            capacity: Option.match(solve(elongation, reach(measured, elongation.places, stretched, rank).length, Option.some(globalThis.Number.POSITIVE_INFINITY)), { onNone: () => 0, onSome: ({ count, length }) => count * length * nuqta }),
            continuous: false,
            take: (current: Measured, amount: number) => {
                const jalted = stretched ? reach(current, elongation.places, true, rank).reduce((probing, cluster) => probe(probing, cluster, amount - (probing.addedWidth(MECHANISM) - current.addedWidth(MECHANISM))), current) : current;
                return elongate(jalted, elongation, reach(jalted, elongation.places, false, rank), Option.some(amount - (jalted.addedWidth(MECHANISM) - current.addedWidth(MECHANISM))));
            },
        };
    });
const kashidaJustification: JustificationBehavior = {
    mechanism: MECHANISM,
    prepared: kashidaPrepared,
    ranks: kashidaRanks,
    mechanisms: kashidaMechanisms,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { drawsKashida, kashidaJustification, TATWEEL };
