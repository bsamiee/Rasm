import { Array, Equal, Function, Match, Number, Option, Order, Predicate, Struct, Tuple } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { JoiningGroup } from 'icu';
import type { Justification } from '#/composition/justification';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { ArabicJoins } from '#/script-families/perso-arabic/joins';
import { ScriptFamily } from '#/script-families/script-family';
import { Profile } from '#/shaping/profile';
import { ShapedText } from '#/shaping/shaped-text';
import { Span } from '#/text/span';
import { TextStyle } from '#/text/style';

// --- [TYPES] ---------------------------------------------------------------------------

type Elongation = Extract<TextStyle['kashida'], { readonly _tag: 'Tatweel' | 'Stretched' }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TATWEEL = 0x6_40;
const mechanism = 'kashida';
const BY_RANK = Order.Struct({ rank: Order.Number, cluster: Order.flip(Order.Number) });
const BY_ADDED_WIDTH = Order.mapInput(Order.Number, (justification: Justification) => justification.addedWidth(mechanism));
const SAFE_TO_INSERT = new WeakMap<ShapedText, Map<number, boolean>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const tatweelAdvance = (face: Face) => Option.filter(face.advance(TATWEEL), Number.isGreaterThan(0));
const nuqtaWidth = (face: Face) =>
    Option.flatMap(face.glyph(0x6_28), (glyph) =>
        Option.liftPredicate(
            Profile.traceOutline(face.font, glyph)
                .map((contour) => Array.match(contour.map(Tuple.get(0)), { onEmpty: () => 0, onNonEmpty: (points) => Array.max(points, Order.Number) - Array.min(points, Order.Number) }))
                .filter(Number.isGreaterThan(0)),
            Array.isArrayNonEmpty,
        ).pipe(Option.map((widths) => face.em(Array.min(widths, Order.Number)))),
    );
const elongationOf = (settings: Pick<TextStyle, 'kashida'>) => Option.liftPredicate(settings.kashida, TextStyle.fields.kashida.schema.elongated);
const matchesGroups = (groups: Elongation['places'][number]['before']) => (group: JoiningGroup) => Option.match(groups, { onNone: Function.constTrue, onSome: (set) => set.groups.includes(group.value) !== set.except });
const lengthen = (run: Justification['run'], chosen: readonly number[], tatweels: number) => {
    const shifted = (offset: number, precedes: (cluster: number, offset: number) => boolean) => offset + tatweels * chosen.filter((cluster) => precedes(cluster, offset)).length;
    const text = chosen.reduceRight((inserting, cluster) => `${inserting.slice(0, cluster)}${String.fromCodePoint(TATWEEL).repeat(tatweels)}${inserting.slice(cluster)}`, run.text);
    const features = run.features.map(({ tag, value, start, end }) => new Feature(tag, value, shifted(start, Number.isLessThanOrEqualTo), Math.min(shifted(end, Number.isLessThan), Feature.GLOBAL_END)));
    const kerns = run.kerns.map(({ index, length, ...row }) => ({ ...row, index: shifted(index, Number.isLessThanOrEqualTo), length: shifted(index + length, Number.isLessThan) - shifted(index, Number.isLessThanOrEqualTo) }));
    return { shifted, run: { ...run, text, item: Option.map(run.item, ({ start, end }) => Span.make({ start: shifted(start, Number.isLessThanOrEqualTo), end: shifted(end, Number.isLessThan) })), features, kerns } };
};
const eligible = (justification: Justification, { places }: Pick<Elongation, 'places'>, { stretched, rank }: { readonly stretched: boolean; readonly rank: Option.Option<number> }) => {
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
    const rows = places.filter((row) => row.stage === (Option.isNone(rank) ? 'text' : 'line'));
    return Span.words(shaped.text)
        .flatMap((word) => ArabicJoins.find(shaped.text, word).map((join) => ({ word, join, letters: ArabicJoins.groups(join.slice(shaped.text)) })))
        .flatMap(({ word, join, letters }) =>
            Array.window(letters, 2).flatMap(([before, after], at) => {
                const next = Option.map(Array.get(letters, at + 2), Struct.get('group'));
                return Array.findFirst(
                    rows,
                    (row) => matchesGroups(row.before)(before.group) && matchesGroups(row.after)(after.group) && Option.match(row.next, { onNone: Function.constTrue, onSome: Match.valueTags({ End: () => Option.isNone(next), Letter: ({ groups }) => Option.exists(next, matchesGroups(groups)) }) }),
                ).pipe(
                    Option.map((row) => ({ word, cluster: join.start + after.offset, rank: row.rank })),
                    Option.toArray,
                );
            }),
        )
        .toSorted(BY_RANK)
        .reduce(
            (held, place) =>
                held.has(place.word) ||
                !clusters.has(place.cluster) ||
                !(
                    alternated.has(place.cluster) ||
                    safe.getOrInsertComputed(place.cluster, () => {
                        const base = ShapedText.of(face, { ...run, item: Option.some(place.word) }, settings).glyphs.map(Struct.omit(['flags']));
                        const inserted = ShapedText.of(face, { ...lengthen(run, [place.cluster], 1).run, item: Option.some(Span.make({ start: place.word.start, end: place.word.end + 1 })) }, settings)
                            .glyphs.filter((glyph) => glyph.cluster !== place.cluster)
                            .map((glyph) => ({ ...Struct.omit(glyph, ['flags']), cluster: glyph.cluster > place.cluster ? glyph.cluster - 1 : glyph.cluster }));
                        return Equal.equals(base, inserted);
                    })
                )
                    ? held
                    : held.set(place.word, place),
            new Map<Span, { readonly cluster: number; readonly rank: number }>(),
        )
        .values()
        .filter((place) => Option.match(rank, { onNone: Function.constTrue, onSome: (wanted) => place.rank === wanted }))
        .map(Struct.get('cluster'))
        .toArray();
};
const solve = ({ lower, upper, limit, fractional }: Elongation, { places, dot, extender }: { readonly places: number; readonly dot: number; readonly extender: number }, room: Option.Option<number>) => {
    const most = Math.min(places, Option.getOrElse(limit, Function.constant(places)));
    const { unit, minimum, maximum } = fractional ? { unit: dot, minimum: lower, maximum: upper } : { unit: extender, minimum: Math.ceil(((lower * dot) / extender) * (1 - globalThis.Number.EPSILON)), maximum: Math.floor(((upper * dot) / extender) * (1 + globalThis.Number.EPSILON)) };
    return room.pipe(
        Option.map((em) => em / unit),
        Option.match({
            onNone: () => ({ count: most, length: minimum }),
            onSome: (units) => {
                const fitting = Number.clamp(Math.floor(units / minimum), { minimum: 0, maximum: most });
                const count = Math.min(fitting, Math.ceil(units / maximum));
                return fractional
                    ? { count, length: Math.min(maximum, units / count) }
                    : Array.range(1, fitting).reduce(
                          (best, n) => {
                              const length = Math.min(maximum, Math.floor(units / n));
                              return n <= fitting && n * length > best.count * best.length ? { count: n, length } : best;
                          },
                          { count: 0, length: 0 },
                      );
            },
        }),
        Option.liftPredicate(({ count }) => count > 0 && minimum <= maximum),
        Option.map(({ count, length }) => {
            const span = length * unit;
            const tatweels = fractional ? Math.ceil(span / extender) : length;
            return { count, width: count * span, tatweels, scale: span / (tatweels * extender) };
        }),
    );
};
const elongate = (justification: Justification, elongation: Elongation, { clusters, room }: { readonly clusters: readonly number[]; readonly room: Option.Option<number> }) => {
    const glyphScale = justification.settings.spacing.glyph.desired;
    const scaledRoom = room.pipe(
        Option.map((em) => em / glyphScale),
        Option.filter(() => glyphScale > 0),
    );
    return Option.all([nuqtaWidth(justification.face), tatweelAdvance(justification.face)]).pipe(
        Option.filter(() => Option.isNone(room) || Option.isSome(scaledRoom)),
        Option.flatMap(([dot, extender]) => solve(elongation, { places: clusters.length, dot, extender }, elongation.fractional ? scaledRoom : Option.map(scaledRoom, (em) => em + globalThis.Number.EPSILON * (2 * justification.shaped.advance + Math.max(0, em))))),
        Option.map(({ count, tatweels, scale }) => {
            const chosen = Array.sort(Array.take(clusters, count), Order.Number);
            const { shifted, run } = lengthen(justification.run, chosen, tatweels);
            const elongated = justification.reshape(
                run,
                new Map([...justification.scales.entries().map(([cluster, ratio]) => [shifted(cluster, Number.isLessThanOrEqualTo), ratio] as const), ...Array.cartesian(chosen, Array.makeBy(tatweels, Function.identity)).map(([cluster, index]) => [shifted(cluster, Number.isLessThan) + index, scale] as const)]),
            );
            return { elongated, gain: elongated.shaped.advance - justification.shaped.advance };
        }),
        Option.filter(({ elongated, gain }) => gain > 0 && !Option.exists(scaledRoom, (limit) => gain > limit + globalThis.Number.EPSILON * (justification.shaped.advance + elongated.shaped.advance))),
        Option.match({ onNone: () => justification, onSome: ({ elongated, gain }) => elongated.gain(mechanism, gain) }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const KashidaJustification = {
    mechanism,
    joins: (text: string) => Span.words(text).flatMap((word) => ArabicJoins.find(text, word)),
    isSupported: (face: Face, text: string) => {
        const families = Span.words(text).map((word) => ScriptFamily.of(word.slice(text)));
        return Option.isSome(tatweelAdvance(face)) || face.layout.substitutions.has(Layout.justificationAlternates) || (Array.isReadonlyArrayNonEmpty(families) && families.every((family) => Option.contains(family, 'latin')));
    },
    prepare: (justification: Justification) => Option.match(elongationOf(justification.settings), { onNone: () => justification, onSome: (elongation) => elongate(justification, elongation, { clusters: eligible(justification, elongation, { stretched: false, rank: Option.none() }), room: Option.none() }) }),
    ranks: (settings: Pick<TextStyle, 'kashida'>) => Option.match(elongationOf(settings), { onNone: Array.empty<number>, onSome: ({ places }) => places.map(Struct.get('rank')) }),
    mechanisms: (justification: Justification, rank: number) =>
        Option.match(Option.all([elongationOf(justification.settings), nuqtaWidth(justification.face)]), {
            onNone: Array.empty,
            onSome: ([elongation, nuqta]) => {
                const stretched = Predicate.isTagged(elongation, 'Stretched');
                const places = eligible(justification, elongation, { stretched, rank: Option.some(rank) }).length;
                const capacity = stretched
                    ? Math.min(places, Option.getOrElse(elongation.limit, Function.constant(places))) * elongation.upper * nuqta
                    : tatweelAdvance(justification.face).pipe(
                          Option.flatMap((extender) => solve(elongation, { places, dot: nuqta, extender }, Option.some(globalThis.Number.POSITIVE_INFINITY))),
                          Option.match({ onNone: Function.constant(0), onSome: Struct.get('width') }),
                      );
                return [
                    {
                        capacity: capacity * Math.max(0, justification.settings.spacing.glyph.desired),
                        continuous: false,
                        take: (current: Justification, amount: number) => {
                            const added = (state: Justification) => (state.addedWidth(mechanism) - current.addedWidth(mechanism)) * current.settings.spacing.glyph.desired;
                            const { state, applied } = (stretched ? eligible(current, elongation, { stretched, rank: Option.some(rank) }) : []).reduce(
                                (held, cluster) => {
                                    const left = amount - added(held.state);
                                    return Array.findFirst(held.state.shaped.glyphs, (each) => each.cluster === cluster && held.state.face.layout.covers(Layout.justificationAlternates, each.glyph)).pipe(
                                        Option.filter(() => left > 0 && !Option.exists(elongation.limit, (cap) => held.applied.size >= cap)),
                                        Option.map((target) =>
                                            Array.getSomes(held.state.face.layout.variants(Layout.justificationAlternates, target.glyph).map((_, index) => held.state.applyFeature(new Feature(Layout.justificationAlternates, index + 1, cluster, cluster + 1), left))).map(({ next, gain }) => next.gain(mechanism, gain)),
                                        ),
                                        Option.filter(Array.isArrayNonEmpty),
                                        Option.match({ onNone: () => held, onSome: (probes) => ({ state: Array.max(probes, BY_ADDED_WIDTH), applied: new Set([...held.applied, cluster]) }) }),
                                    );
                                },
                                { state: current, applied: new Set<number>() },
                            );
                            const remaining = Option.map(elongation.limit, (cap) => cap - applied.size);
                            return Option.exists(remaining, (cap) => cap <= 0)
                                ? state
                                : elongate(state, { ...elongation, limit: remaining }, { clusters: eligible(state, elongation, { stretched: false, rank: Option.some(rank) }).filter((cluster) => !applied.has(cluster)), room: Option.some(Math.max(0, amount - added(state))) });
                        },
                    },
                ];
            },
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { KashidaJustification };
