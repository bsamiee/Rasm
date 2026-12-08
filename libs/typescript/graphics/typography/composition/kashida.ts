import { Array, Equal, Function, Match, Number, Option, Order, Predicate, Schema, Struct } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { JoiningGroup } from 'icu';
import type { Justification } from '#/composition/justification';
import { Layout } from '#/font/layout';
import { ShapedText } from '#/shaping/shaped-text';
import { ParagraphStyle } from '#/style/paragraph';
import { Joining } from '#/text/joining';
import { Span } from '#/text/span';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Elongation = Extract<ParagraphStyle['kashida'], { readonly _tag: 'Tatweel' | 'Stretched' }>;
type Extender = { readonly character: string; readonly advance: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const BY_RANK = Order.Struct({ rank: Order.Number, cluster: Order.flip(Order.Number) });
const BY_PLACE = Order.Struct({ rank: Order.Number, distance: Order.Number });
const BY_ADDED_WIDTH = Order.mapInput(Order.Number, (state: Justification) => state.added.kashida);
const SAFE_TO_INSERT = new WeakMap<ShapedText, Map<number, boolean>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const extender = ({ face, font, style, script }: Pick<Justification, 'face' | 'font' | 'style' | 'script'>): Option.Option<Extender> => {
    const stated = face.font.face.extenderGlyphs(script.code, Option.getOrUndefined(style.language));
    return Joining.extender(script.code).pipe(
        Option.flatMap((codePoint) => Option.map(face.glyph(codePoint), (glyph) => ({ character: String.fromCodePoint(codePoint), glyph }))),
        Option.filter(({ glyph }) => stated.length === 0 || stated.includes(glyph)),
        Option.map(({ character, glyph }) => ({ character, advance: font.em(font.font.glyphHAdvance(glyph)) * style.size })),
        Option.filter(({ advance }) => advance > 0),
    );
};
const joins = ({ text, words }: Pick<Words, 'text' | 'words'>) => words.flatMap(({ span }) => Joining.joins(text, span).map((join) => ({ word: span, join })));
const elongationOf = (paragraph: Pick<ParagraphStyle, 'kashida'>) => Option.liftPredicate(paragraph.kashida, ParagraphStyle.fields.kashida.schema.elongated);
const members = Function.memoize((set: Option.Option.Value<Elongation['places'][number]['before']>) => new Set(Array.getSomes(set.groups.map((name) => Schema.decodeOption(Joining.Group)(name))).map((group) => group.toIntegerValue())));
const matchesGroups = (groups: Elongation['places'][number]['before']) => (group: JoiningGroup) => Option.match(groups, { onNone: Function.constTrue, onSome: (set) => members(set).has(group.toIntegerValue()) !== set.except });
const lengthen = ({ run, words }: Pick<Justification, 'run' | 'words'>, chosen: readonly number[], inserted: string) => {
    const shifted = (offset: number, precedes: (cluster: number, offset: number) => boolean) => offset + inserted.length * chosen.filter((cluster) => precedes(cluster, offset)).length;
    const moved = ({ start, end }: Span) => Span.make({ start: shifted(start, Number.isLessThan), end: shifted(end, Number.isLessThan) });
    const text = chosen.reduceRight((inserting, cluster) => `${inserting.slice(0, cluster)}${inserted}${inserting.slice(cluster)}`, run.text);
    const features = run.features.map(({ tag, value, start, end }) => new Feature(tag, value, shifted(start, Number.isLessThanOrEqualTo), Math.min(shifted(end, Number.isLessThan), Feature.GLOBAL_END)));
    const kerns = run.kerns.map(({ index, length, ...row }) => ({ ...row, index: shifted(index, Number.isLessThanOrEqualTo), length: shifted(index + length, Number.isLessThan) - shifted(index, Number.isLessThanOrEqualTo) }));
    return { shifted, run: { ...run, text, item: Option.map(run.item, moved), features, kerns }, words: new Words({ text, words: words.words.map((word) => Words.Word[word._tag]({ span: moved(word.span) })) }) };
};
const eligible = (state: Justification, { places }: Pick<Elongation, 'places'>, { unit: { character }, stretched, rank }: { readonly unit: Extender; readonly stretched: boolean; readonly rank: Option.Option<number> }) => {
    const { face, font, style, run, shaped, words, script } = state;
    const clusters = new Set(shaped.glyphs.map(Struct.get('cluster')));
    const alternated = new Set(shaped.glyphs.filter((glyph) => stretched && face.layout.covers(Layout.justificationAlternates, glyph.glyph)).map(Struct.get('cluster')));
    const safe = SAFE_TO_INSERT.getOrInsertComputed(
        shaped,
        () =>
            new Map(
                ShapedText.of(font, { ...run, flags: Array.union(run.flags, ['PRODUCE_SAFE_TO_INSERT_TATWEEL' as const]) }, style)
                    .glyphs.filter(({ flags }) => flags.includes('SAFE_TO_INSERT_TATWEEL'))
                    .map(({ cluster }) => [cluster, true] as const),
            ),
    );
    const rows = places.filter((row) => row.stage === (Option.isNone(rank) ? 'text' : 'line') && Option.match(row.script, { onNone: Function.constTrue, onSome: (code) => code === script.code }));
    const item = Option.getOrElse(run.item, () => Span.of(run.text));
    return words.words
        .filter(({ span }) => span.overlaps(item))
        .flatMap(({ span }) => {
            const letters = Joining.groups(span.slice(run.text)).map(({ offset, group }) => ({ at: span.start + offset, group }));
            return Joining.joins(run.text, span).map((join) => ({ word: span, letters, joined: letters.filter(({ at }) => join.contains(at)) }));
        })
        .flatMap(({ word, letters, joined }) =>
            Array.window(joined, 2).flatMap(([before, after], at) => {
                const next = Option.map(Array.get(joined, at + 2), Struct.get('group'));
                const index = letters.indexOf(before);
                const half = index < Math.floor((letters.length - 1) / 2) ? 'start' : 'end';
                return rows
                    .filter(
                        (row) =>
                            matchesGroups(row.before)(before.group) &&
                            matchesGroups(row.after)(after.group) &&
                            Option.match(row.next, { onNone: Function.constTrue, onSome: Match.valueTags({ End: () => Option.isNone(next), Letter: ({ groups }) => Option.exists(next, matchesGroups(groups)) }) }) &&
                            Option.match(row.half, { onNone: Function.constTrue, onSome: (wanted) => wanted === half }),
                    )
                    .map((row) => ({ word, cluster: after.at, rank: row.rank, distance: Option.contains(row.half, 'start') ? index : letters.length - 2 - index }));
            }),
        )
        .toSorted(BY_PLACE)
        .reduce(
            (held, place) =>
                held.has(place.word) ||
                !clusters.has(place.cluster) ||
                !(
                    alternated.has(place.cluster) ||
                    safe.getOrInsertComputed(place.cluster, () => {
                        const base = ShapedText.of(font, { ...run, item: Option.some(place.word) }, style);
                        const inserted = ShapedText.of(font, { ...lengthen(state, [place.cluster], character).run, item: Option.some(Span.make({ start: place.word.start, end: place.word.end + character.length })) }, style);
                        return (
                            inserted.advance() > base.advance() &&
                            Equal.equals(
                                base.glyphs.map(Struct.omit(['flags'])),
                                inserted.glyphs.filter((glyph) => glyph.cluster !== place.cluster).map((glyph) => ({ ...Struct.omit(glyph, ['flags']), cluster: glyph.cluster > place.cluster ? glyph.cluster - character.length : glyph.cluster })),
                            )
                        );
                    })
                )
                    ? held
                    : held.set(place.word, place),
            new Map<Span, { readonly cluster: number; readonly rank: number }>(),
        )
        .values()
        .filter((place) => Option.match(rank, { onNone: Function.constTrue, onSome: (wanted) => place.rank === wanted }))
        .toArray()
        .toSorted(BY_RANK)
        .map(Struct.get('cluster'));
};
const solve = ({ lower, upper, limit, fractional }: Elongation, { places, advance }: { readonly places: number; readonly advance: number }, room: Option.Option<number>) => {
    const most = Math.min(places, Option.getOrElse(limit, Function.constant(places)));
    return room.pipe(
        Option.map((width) => width / advance),
        Option.match({
            onNone: () => ({ count: most, length: lower }),
            onSome: (units) => {
                const fitting = Number.clamp(Math.floor(units / lower), { minimum: 0, maximum: most });
                const count = Math.min(fitting, Math.ceil(units / upper));
                return fractional
                    ? { count, length: Math.min(upper, units / count) }
                    : Array.range(1, fitting).reduce(
                          (best, n) => {
                              const length = Math.min(upper, Math.floor(units / n));
                              return n <= fitting && n * length > best.count * best.length ? { count: n, length } : best;
                          },
                          { count: 0, length: 0 },
                      );
            },
        }),
        Option.liftPredicate(({ count }) => count > 0),
        Option.map(({ count, length }) => {
            const extenders = Math.ceil(length);
            return { count, width: count * length * advance, extenders, scale: length / extenders };
        }),
    );
};
const elongate = (state: Justification, elongation: Elongation, { unit, clusters, room }: { readonly unit: Extender; readonly clusters: readonly number[]; readonly room: Option.Option<number> }) => {
    const scaledRoom = Option.map(room, (width) => width / state.paragraph.spacing.glyph.desired);
    return solve(elongation, { places: clusters.length, advance: unit.advance }, elongation.fractional ? scaledRoom : Option.map(scaledRoom, (width) => width + globalThis.Number.EPSILON * (2 * state.shaped.advance() + Math.max(0, width)))).pipe(
        Option.map(({ count, extenders, scale }) => {
            const chosen = Array.sort(Array.take(clusters, count), Order.Number);
            const { shifted, run, words } = lengthen(state, chosen, unit.character.repeat(extenders));
            const elongated = state.reshape({
                run,
                words,
                scales: new Map([
                    ...state.scales.entries().map(([cluster, ratio]) => [shifted(cluster, Number.isLessThanOrEqualTo), ratio] as const),
                    ...Array.cartesian(chosen, Array.makeBy(extenders, Function.identity)).map(([cluster, index]) => [shifted(cluster, Number.isLessThan) + index * unit.character.length, scale] as const),
                ]),
            });
            return { elongated, gain: elongated.shaped.advance() - state.shaped.advance() };
        }),
        Option.filter(({ elongated, gain }) => gain > 0 && !Option.exists(scaledRoom, (limit) => gain > limit + globalThis.Number.EPSILON * (state.shaped.advance() + elongated.shaped.advance()))),
        Option.match({ onNone: () => state, onSome: ({ elongated, gain }) => elongated.gain('kashida', gain) }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Kashida = {
    joins,
    isSupported: (item: Pick<Justification, 'face' | 'font' | 'style' | 'script'>) => item.script.spacing !== 'cursive' || Option.isSome(extender(item)),
    prepare: (state: Justification) =>
        Option.match(Option.all([elongationOf(state.paragraph), extender(state)]), {
            onNone: () => state,
            onSome: ([elongation, unit]) => elongate(state, elongation, { unit, clusters: eligible(state, elongation, { unit, stretched: false, rank: Option.none() }), room: Option.none() }),
        }),
    ranks: (paragraph: Pick<ParagraphStyle, 'kashida'>) => Option.match(elongationOf(paragraph), { onNone: Array.empty<number>, onSome: ({ places }) => places.filter((row) => row.stage === 'line').map(Struct.get('rank')) }),
    mechanisms: (state: Justification, rank: number) =>
        Option.match(Option.all([elongationOf(state.paragraph), extender(state)]), {
            onNone: Array.empty,
            onSome: ([elongation, unit]) => {
                const stretched = Predicate.isTagged(elongation, 'Stretched');
                const capacity = Option.match(solve(elongation, { places: eligible(state, elongation, { unit, stretched: false, rank: Option.some(rank) }).length, advance: unit.advance }, Option.some(globalThis.Number.POSITIVE_INFINITY)), { onNone: Function.constant(0), onSome: Struct.get('width') });
                return [
                    {
                        mechanism: 'kashida' as const,
                        capacity: capacity * Math.max(0, state.paragraph.spacing.glyph.desired),
                        continuous: false,
                        take: (current: Justification, amount: number) => {
                            const added = (held: Justification) => (held.added.kashida - current.added.kashida) * current.paragraph.spacing.glyph.desired;
                            const { state: alternated, applied } = (stretched ? eligible(current, elongation, { unit, stretched, rank: Option.some(rank) }) : []).reduce(
                                (held, cluster) => {
                                    const left = amount - added(held.state);
                                    return Array.findFirst(held.state.shaped.glyphs, (each) => each.cluster === cluster && held.state.face.layout.covers(Layout.justificationAlternates, each.glyph)).pipe(
                                        Option.filter(() => left > 0 && !Option.exists(elongation.limit, (cap) => held.applied.size >= cap)),
                                        Option.map((target) =>
                                            Array.getSomes(Array.makeBy(Math.max(1, held.state.face.layout.variants(Layout.justificationAlternates, target.glyph).length), (index) => held.state.applyFeature(new Feature(Layout.justificationAlternates, index + 1, cluster, cluster + 1), left))).map(({ next, gain }) =>
                                                next.gain('kashida', gain),
                                            ),
                                        ),
                                        Option.filter(Array.isArrayNonEmpty),
                                        Option.match({ onNone: () => held, onSome: (probes) => ({ state: Array.max(probes, BY_ADDED_WIDTH), applied: new Set([...held.applied, cluster]) }) }),
                                    );
                                },
                                { state: current, applied: new Set<number>() },
                            );
                            const alternates = alternated.run.features.filter(({ tag, value, end }) => tag === Layout.justificationAlternates && value > 0 && end !== Feature.GLOBAL_END).map(Struct.get('start'));
                            const taken = alternated.words.words.filter(({ span }) => alternates.some((at) => span.contains(at)));
                            const extending = eligible(alternated, elongation, { unit, stretched: false, rank: Option.some(rank) }).filter((cluster) => alternates.includes(cluster) || !taken.some(({ span }) => span.contains(cluster)));
                            const fresh = extending.filter((cluster) => !applied.has(cluster));
                            return elongate(
                                alternated,
                                { ...elongation, limit: Option.none() },
                                {
                                    unit,
                                    clusters: [...Option.match(elongation.limit, { onNone: () => fresh, onSome: (cap) => fresh.slice(0, cap - applied.size) }), ...extending.filter((cluster) => applied.has(cluster))],
                                    room: Option.some(Math.max(0, amount - added(alternated))),
                                },
                            );
                        },
                    },
                ];
            },
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kashida };
