import { Array, Boolean, Equal, Function, Match, Number, Option, Order, Predicate, Result, Struct, Tuple } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { JoiningGroup } from 'icu';
import type { Justification } from '#/composition/justification';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { ArabicJoins } from '#/script-families/perso-arabic/joins';
import { Kashida } from '#/script-families/perso-arabic/style';
import { ScriptFamily } from '#/script-families/script-family';
import { Profile } from '#/shaping/profile';
import { ShapedText } from '#/shaping/shaped-text';
import { Span } from '#/text/span';
import type { TextStyle } from '#/text/style';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TATWEEL_CODE_POINT = 0x6_40;
const TATWEEL = String.fromCodePoint(TATWEEL_CODE_POINT);
const BEH = 0x6_28;
const MECHANISM = 'kashida';
const BY_RANK = Order.Struct({ rank: Order.Number, cluster: Order.flip(Order.Number) });
const BY_ADDED_WIDTH = Order.mapInput(Order.Number, (justification: Justification) => justification.addedWidth(MECHANISM));
const SAFE_TO_INSERT = new WeakMap<ShapedText, Map<number, boolean>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FACE]

const tatweelAdvance = (face: Face) => Option.filter(face.advance(TATWEEL_CODE_POINT), Number.isGreaterThan(0));
const nuqtaWidth = (face: Face) =>
    Option.flatMap(face.glyph(BEH), (glyph) => {
        const widths = Profile.traceOutline(face.font, glyph)
            .map((contour) => contour.map(Tuple.get(0)))
            .map((xs) => Array.match(xs, { onEmpty: () => 0, onNonEmpty: (points) => Array.max(points, Order.Number) - Array.min(points, Order.Number) }))
            .filter(Number.isGreaterThan(0));
        return Array.isArrayNonEmpty(widths) ? Option.some(face.em(Array.min(widths, Order.Number))) : Option.none();
    });
const isSupported = (face: Face, text: string) => {
    const families = Span.words(text).map((word) => ScriptFamily.of(word.slice(text)));
    return Option.isSome(tatweelAdvance(face)) || face.layout.substitutions.has(Layout.justificationAlternates) || (Array.isReadonlyArrayNonEmpty(families) && families.every((family) => Option.contains(family, 'latin')));
};

// --- [PLACES]

const elongationOf = (settings: Pick<TextStyle, 'kashida'>) => Option.liftPredicate(settings.kashida, Kashida.elongated);
const matchesGroups = (groups: Option.Option.Value<ReturnType<typeof elongationOf>>['places'][number]['before']) => (group: JoiningGroup) => Option.match(groups, { onNone: Function.constTrue, onSome: ({ groups: listed, except }) => listed.includes(group.value) !== except });
const candidates = (text: string, join: Span, rows: Option.Option.Value<ReturnType<typeof elongationOf>>['places']) => {
    const letters = ArabicJoins.groups(join.slice(text));
    const pairs = Array.window(letters, 2).map(([before, after], at) => ({ before, after, next: Option.map(Array.get(letters, at + 2), Struct.get('group')) }));
    const matched = Array.cartesian(pairs, rows).filter(
        ([{ before, after, next }, row]) => matchesGroups(row.before)(before.group) && matchesGroups(row.after)(after.group) && Option.match(row.next, { onNone: Function.constTrue, onSome: Match.valueTags({ End: () => Option.isNone(next), Letter: ({ groups }) => Option.exists(next, matchesGroups(groups)) }) }),
    );
    return new Map(matched.toReversed().map(([{ after }, { rank }]) => [join.start + after.offset, rank] as const))
        .entries()
        .map(([cluster, rank]) => ({ cluster, rank }))
        .toArray();
};

// --- [ELONGATION]

const lengthen = (run: Justification['run'], chosen: readonly number[], tatweels: number) => {
    const shifted = (offset: number, precedes: (cluster: number, offset: number) => boolean) => offset + tatweels * chosen.filter((cluster) => precedes(cluster, offset)).length;
    const text = chosen.reduceRight((inserting, cluster) => `${inserting.slice(0, cluster)}${TATWEEL.repeat(tatweels)}${inserting.slice(cluster)}`, run.text);
    const features = run.features.map(({ tag, value, start, end }) => new Feature(tag, value, shifted(start, Number.isLessThanOrEqualTo), Math.min(shifted(end, Number.isLessThan), Feature.GLOBAL_END)));
    const kerns = run.kerns.map(({ index, length, ...row }) => ({ ...row, index: shifted(index, Number.isLessThanOrEqualTo), length: shifted(index + length, Number.isLessThan) - shifted(index, Number.isLessThanOrEqualTo) }));
    return { shifted, run: { ...run, text, item: Option.map(run.item, ({ start, end }) => Span.make({ start: shifted(start, Number.isLessThanOrEqualTo), end: shifted(end, Number.isLessThan) })), features, kerns } };
};
const insert = (justification: Justification, chosen: readonly number[], tatweels: number, scale: number, room: Option.Option<number>): Justification => {
    const { shifted, run } = lengthen(justification.run, chosen, tatweels);
    const scales = [...justification.scales.entries().map(([cluster, ratio]) => [shifted(cluster, Number.isLessThanOrEqualTo), ratio] as const), ...Array.cartesian(chosen, Array.makeBy(tatweels, Function.identity)).map(([cluster, index]) => [shifted(cluster, Number.isLessThan) + index, scale] as const)];
    const elongated = justification.reshape(run, new Map(scales));
    const [before, after] = [justification.shaped.advance, elongated.shaped.advance];
    const gain = after - before;
    const tolerance = globalThis.Number.EPSILON * (before + after);
    return gain > 0 && !Option.exists(room, (limit) => gain > limit + tolerance) ? elongated.gain(MECHANISM, gain) : justification;
};
const checkSafeInsert = (justification: Justification, word: Span, cluster: number, safe: Map<number, boolean>) =>
    safe.getOrInsertComputed(cluster, () => {
        const { face, run, settings } = justification;
        const base = ShapedText.of(face, { ...run, item: Option.some(word) }, settings).glyphs.map(Struct.omit(['flags']));
        const inserted = ShapedText.of(face, { ...lengthen(run, [cluster], 1).run, item: Option.some(Span.make({ start: word.start, end: word.end + 1 })) }, settings)
            .glyphs.filter((glyph) => glyph.cluster !== cluster)
            .map((glyph) => ({ ...Struct.omit(glyph, ['flags']), cluster: glyph.cluster > cluster ? glyph.cluster - 1 : glyph.cluster }));
        return Equal.equals(base, inserted);
    });
const eligible = (justification: Justification, rows: Option.Option.Value<ReturnType<typeof elongationOf>>['places'], stretched: boolean, stage: (typeof rows)[number]['stage']) => {
    const { face, settings, run, shaped } = justification;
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
    const stageRows = rows.filter((row) => row.stage === stage);
    const joinsByWord = Span.words(shaped.text).flatMap((word) => Array.cartesian([word], ArabicJoins.find(shaped.text, word)));
    const ranked = joinsByWord
        .flatMap(([word, join]) => Array.cartesian([word], candidates(shaped.text, join, stageRows)))
        .map(([word, place]) => ({ word, ...place }))
        .toSorted(BY_RANK);
    return ranked
        .reduce((chosen, { word, cluster, rank }) => (chosen.has(word) || !clusters.has(cluster) || !(alternated.has(cluster) || checkSafeInsert(justification, word, cluster, safe)) ? chosen : chosen.set(word, { cluster, rank })), new Map<Span, { readonly cluster: number; readonly rank: number }>())
        .values()
        .toArray();
};
const reach = (justification: Justification, rows: Parameters<typeof eligible>[1], stretched: boolean, rank: number) =>
    eligible(justification, rows, stretched, 'line')
        .filter((place) => place.rank === rank)
        .map(Struct.get('cluster'));
const solve = ({ lower, upper, limit, fractional }: Option.Option.Value<ReturnType<typeof elongationOf>>, places: number, dot: number, extender: number, room: Option.Option<number>) => {
    const most = Math.min(places, Option.getOrElse(limit, Function.constant(places)));
    const unit = fractional ? dot : extender;
    const minimum = fractional ? lower : Math.ceil(((lower * dot) / unit) * (1 - globalThis.Number.EPSILON));
    const maximum = fractional ? upper : Math.floor(((upper * dot) / unit) * (1 + globalThis.Number.EPSILON));
    const solveForUnits = (units: number) => {
        const fitting = Number.clamp(Math.floor(units / minimum), { minimum: 0, maximum: most });
        return Match.value({ fitting, infinite: units === globalThis.Number.POSITIVE_INFINITY, fractional }).pipe(
            Match.whenOr({ fitting: 0 }, { infinite: true }, () => ({ count: fitting, length: maximum })),
            Match.when({ fractional: true }, () => {
                const count = Math.min(fitting, Math.ceil(units / maximum));
                return { count, length: Math.min(maximum, units / count) };
            }),
            Match.orElse(() =>
                Array.range(1, fitting).reduce(
                    (best, count) => {
                        const length = Math.min(maximum, Math.floor(units / count));
                        return count * length > best.count * best.length ? { count, length } : best;
                    },
                    { count: 0, length: 0 },
                ),
            ),
        );
    };
    return Boolean.match(most === 0 || minimum > maximum, {
        onTrue: () => Option.none(),
        onFalse: () =>
            room.pipe(
                Option.map((em) => em / unit),
                Option.match({
                    onNone: () => ({ count: most, length: minimum }),
                    onSome: solveForUnits,
                }),
                Option.liftPredicate(({ count }) => count > 0),
                Option.map(({ count, length }) => {
                    const span = length * unit;
                    const tatweels = fractional ? Math.ceil(span / extender) : length;
                    return { count, width: count * span, tatweels, scale: fractional ? span / (tatweels * extender) : 1 };
                }),
            ),
    });
};
const elongate = (justification: Justification, elongation: Parameters<typeof solve>[0], clusters: readonly number[], room: Option.Option<number>) =>
    Option.all([nuqtaWidth(justification.face), tatweelAdvance(justification.face)]).pipe(
        Option.flatMap(([dot, extender]) => {
            const available = Option.map(room, (em) => em + globalThis.Number.EPSILON * (2 * justification.shaped.advance + Math.max(0, em)));
            return solve(elongation, clusters.length, dot, extender, available);
        }),
        Option.match({
            onNone: () => justification,
            onSome: ({ count, tatweels, scale }) => insert(justification, Array.sort(Array.take(clusters, count), Order.Number), tatweels, scale, room),
        }),
    );
const probe = (current: Justification, cluster: number, left: number) =>
    Option.match(
        Array.findFirst(current.shaped.glyphs, (each) => each.cluster === cluster),
        {
            onNone: () => current,
            onSome: (target) => {
                const variants = current.face.layout.variants(Layout.justificationAlternates, target.glyph);
                const probes = Array.filterMap(variants, (_, index) =>
                    Option.match(current.applyFeature(new Feature(Layout.justificationAlternates, index + 1, cluster, cluster + 1), left), {
                        onNone: () => Result.failVoid,
                        onSome: (applied) => Result.succeed(applied.next.gain(MECHANISM, applied.gain)),
                    }),
                );
                return Array.isArrayNonEmpty(probes) ? Array.max(probes, BY_ADDED_WIDTH) : current;
            },
        },
    );

// --- [JUSTIFICATION]

const prepareKashida = (justification: Justification) =>
    Option.match(elongationOf(justification.settings), {
        onNone: () => justification,
        onSome: (elongation) => elongate(justification, elongation, eligible(justification, elongation.places, false, 'text').map(Struct.get('cluster')), Option.none()),
    });
const kashidaRanks = (settings: Pick<TextStyle, 'kashida'>) => Option.match(elongationOf(settings), { onNone: Array.empty<number>, onSome: ({ places }) => places.map(Struct.get('rank')) });
const kashidaMechanisms = (justification: Justification, rank: number) =>
    Option.match(Option.all([elongationOf(justification.settings), nuqtaWidth(justification.face)]), {
        onNone: Array.empty,
        onSome: ([elongation, nuqta]) => {
            const stretched = Predicate.isTagged(elongation, 'Stretched');
            const places = reach(justification, elongation.places, stretched, rank).length;
            const capacity = stretched
                ? Math.min(places, Option.getOrElse(elongation.limit, Function.constant(places))) * elongation.upper * nuqta
                : tatweelAdvance(justification.face).pipe(
                      Option.flatMap((extender) => solve(elongation, places, nuqta, extender, Option.some(globalThis.Number.POSITIVE_INFINITY))),
                      Option.match({ onNone: Function.constant(0), onSome: Struct.get('width') }),
                  );
            return [
                {
                    capacity,
                    continuous: false,
                    take: (current: Justification, amount: number) => {
                        const alternated = stretched ? reach(current, elongation.places, true, rank).reduce((probing, cluster) => probe(probing, cluster, amount - (probing.addedWidth(MECHANISM) - current.addedWidth(MECHANISM))), current) : current;
                        return elongate(alternated, elongation, reach(alternated, elongation.places, false, rank), Option.some(amount - (alternated.addedWidth(MECHANISM) - current.addedWidth(MECHANISM))));
                    },
                },
            ];
        },
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const KashidaJustification = {
    tatweel: TATWEEL,
    isSupported,
    mechanism: MECHANISM,
    prepare: prepareKashida,
    ranks: kashidaRanks,
    mechanisms: kashidaMechanisms,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { KashidaJustification };
