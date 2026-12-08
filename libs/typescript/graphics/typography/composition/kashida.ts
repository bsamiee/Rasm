import { Array, Equal, Function, Match, Number, Option, Order, Predicate, Record, Struct } from 'effect';
import { Feature, otTagsFromScriptAndLanguage } from 'harfbuzzjs';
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
const BY_ADDED_WIDTH = Order.mapInput(Order.Number, (state: Justification) => state.added.kashida);
const SAFE_TO_INSERT = new WeakMap<ShapedText, Map<number, boolean>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const extender = ({ face, font, style, script }: Pick<Justification, 'face' | 'font' | 'style' | 'script'>): Option.Option<Extender> => {
    const stated = Array.findFirst(
        otTagsFromScriptAndLanguage(
            script.code,
            Option.getOrElse(style.language, () => ''),
        ).scriptTags,
        (tag) => Record.get(face.extenders, tag),
    );
    return Joining.extender(script.code).pipe(
        Option.flatMap((codePoint) => Option.map(face.glyph(codePoint), (glyph) => ({ character: String.fromCodePoint(codePoint), glyph }))),
        Option.filter(({ glyph }) => Option.match(stated, { onNone: Function.constTrue, onSome: (glyphs) => glyphs.includes(glyph) })),
        Option.map(({ character, glyph }) => ({ character, advance: font.em(font.font.glyphHAdvance(glyph)) * style.size })),
        Option.filter(({ advance }) => advance > 0),
    );
};
const joins = ({ text, words }: Words) => words.flatMap(({ span }) => Joining.joins(text, span).map((join) => ({ word: span, join })));
const elongationOf = (paragraph: Pick<ParagraphStyle, 'kashida'>) => Option.liftPredicate(paragraph.kashida, ParagraphStyle.fields.kashida.schema.elongated);
const matchesGroups = (groups: Elongation['places'][number]['before']) => (group: JoiningGroup) => Option.match(groups, { onNone: Function.constTrue, onSome: (set) => set.groups.includes(group.value) !== set.except });
const lengthen = ({ run, words }: Pick<Justification, 'run' | 'words'>, chosen: readonly number[], inserted: string) => {
    const shifted = (offset: number, precedes: (cluster: number, offset: number) => boolean) => offset + inserted.length * chosen.filter((cluster) => precedes(cluster, offset)).length;
    const moved = ({ start, end }: Span) => Span.make({ start: shifted(start, Number.isLessThanOrEqualTo), end: shifted(end, Number.isLessThan) });
    const text = chosen.reduceRight((inserting, cluster) => `${inserting.slice(0, cluster)}${inserted}${inserting.slice(cluster)}`, run.text);
    const features = run.features.map(({ tag, value, start, end }) => new Feature(tag, value, shifted(start, Number.isLessThanOrEqualTo), Math.min(shifted(end, Number.isLessThan), Feature.GLOBAL_END)));
    const kerns = run.kerns.map(({ index, length, ...row }) => ({ ...row, index: shifted(index, Number.isLessThanOrEqualTo), length: shifted(index + length, Number.isLessThan) - shifted(index, Number.isLessThanOrEqualTo) }));
    return { shifted, run: { ...run, text, item: Option.map(run.item, moved), features, kerns }, words: new Words({ text, words: words.words.map((word) => Words.Word[word._tag]({ span: moved(word.span) })) }) };
};
const eligible = (state: Justification, { places }: Pick<Elongation, 'places'>, { unit: { character }, stretched, rank }: { readonly unit: Extender; readonly stretched: boolean; readonly rank: Option.Option<number> }) => {
    const { face, font, style, run, shaped, words } = state;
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
    const rows = places.filter((row) => row.stage === (Option.isNone(rank) ? 'text' : 'line'));
    return joins(words)
        .map(({ word, join }) => ({ word, join, letters: Joining.groups(join.slice(run.text)) }))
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
                        const base = ShapedText.of(font, { ...run, item: Option.some(place.word) }, style).glyphs.map(Struct.omit(['flags']));
                        const inserted = ShapedText.of(font, { ...lengthen(state, [place.cluster], character).run, item: Option.some(Span.make({ start: place.word.start, end: place.word.end + character.length })) }, style)
                            .glyphs.filter((glyph) => glyph.cluster !== place.cluster)
                            .map((glyph) => ({ ...Struct.omit(glyph, ['flags']), cluster: glyph.cluster > place.cluster ? glyph.cluster - character.length : glyph.cluster }));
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
        Option.liftPredicate(({ count }) => count > 0 && lower <= upper),
        Option.map(({ count, length }) => {
            const extenders = Math.ceil(length);
            return { count, width: count * length * advance, extenders, scale: length / extenders };
        }),
    );
};
const elongate = (state: Justification, elongation: Elongation, { unit, clusters, room }: { readonly unit: Extender; readonly clusters: readonly number[]; readonly room: Option.Option<number> }) => {
    const glyphScale = state.paragraph.spacing.glyph.desired;
    const scaledRoom = room.pipe(
        Option.map((width) => width / glyphScale),
        Option.filter(() => glyphScale > 0),
    );
    return solve(elongation, { places: clusters.length, advance: unit.advance }, elongation.fractional ? scaledRoom : Option.map(scaledRoom, (width) => width + globalThis.Number.EPSILON * (2 * state.shaped.advance() + Math.max(0, width)))).pipe(
        Option.filter(() => Option.isNone(room) || Option.isSome(scaledRoom)),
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
    isSupported: (item: Pick<Justification, 'face' | 'font' | 'style' | 'script'>) => item.script.spacing !== 'cursive' || Option.isSome(extender(item)) || item.face.layout.substitutions.has(Layout.justificationAlternates),
    prepare: (state: Justification) =>
        Option.match(Option.all([elongationOf(state.paragraph), extender(state)]), {
            onNone: () => state,
            onSome: ([elongation, unit]) => elongate(state, elongation, { unit, clusters: eligible(state, elongation, { unit, stretched: false, rank: Option.none() }), room: Option.none() }),
        }),
    ranks: (paragraph: Pick<ParagraphStyle, 'kashida'>) => Option.match(elongationOf(paragraph), { onNone: Array.empty<number>, onSome: ({ places }) => places.map(Struct.get('rank')) }),
    mechanisms: (state: Justification, rank: number) =>
        Option.match(Option.all([elongationOf(state.paragraph), extender(state)]), {
            onNone: Array.empty,
            onSome: ([elongation, unit]) => {
                const stretched = Predicate.isTagged(elongation, 'Stretched');
                const places = eligible(state, elongation, { unit, stretched, rank: Option.some(rank) }).length;
                const capacity = stretched
                    ? Math.min(places, Option.getOrElse(elongation.limit, Function.constant(places))) * elongation.upper * unit.advance
                    : Option.match(solve(elongation, { places, advance: unit.advance }, Option.some(globalThis.Number.POSITIVE_INFINITY)), { onNone: Function.constant(0), onSome: Struct.get('width') });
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
                                            Array.getSomes(held.state.face.layout.variants(Layout.justificationAlternates, target.glyph).map((_, index) => held.state.applyFeature(new Feature(Layout.justificationAlternates, index + 1, cluster, cluster + 1), left))).map(({ next, gain }) => next.gain('kashida', gain)),
                                        ),
                                        Option.filter(Array.isArrayNonEmpty),
                                        Option.match({ onNone: () => held, onSome: (probes) => ({ state: Array.max(probes, BY_ADDED_WIDTH), applied: new Set([...held.applied, cluster]) }) }),
                                    );
                                },
                                { state: current, applied: new Set<number>() },
                            );
                            const remaining = Option.map(elongation.limit, (cap) => cap - applied.size);
                            return Option.exists(remaining, (cap) => cap <= 0)
                                ? alternated
                                : elongate(alternated, { ...elongation, limit: remaining }, { unit, clusters: eligible(alternated, elongation, { unit, stretched: false, rank: Option.some(rank) }).filter((cluster) => !applied.has(cluster)), room: Option.some(Math.max(0, amount - added(alternated))) });
                        },
                    },
                ];
            },
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kashida };
