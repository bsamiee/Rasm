import { Array, Equal, Function, Match, Number, Option, Order, Schema, Struct } from 'effect';
import type { JoiningGroup } from 'icu';
import type { Justification } from '#/composition/justification';
import type { FontInstance } from '#/font/instance';
import { FontLayout } from '#/font/layout';
import { ParagraphStyle } from '#/style/paragraph';
import { Joining } from '#/text/joining';
import { Segmentation } from '#/text/segmentation';
import type { ShapedText } from '#/text/shaped-text';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const BY_RANK = Order.Struct({ rank: Order.Number, cluster: Order.flip(Order.Number) });
const BY_PLACE = Order.Struct({ rank: Order.Number, distance: Order.Number });

// --- [TYPES] ---------------------------------------------------------------------------

type Elongation = Extract<ParagraphStyle['kashida'], { readonly _tag: 'Tatweel' | 'Stretched' }>;
type Row = Elongation['places'][number];
type Extender = { readonly character: string; readonly advance: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const EXTENDERS = Function.memoize((_: FontInstance) => new Map<string, Option.Option<Extender>>());
const extender = ({ shaped: { font }, script }: Pick<Justification, 'shaped' | 'script'>) =>
    EXTENDERS(font).getOrInsertComputed(script.code, (code) =>
        Option.gen(function* () {
            const stated = font.face.handle.extenderGlyphs(code, Option.getOrUndefined(font.character.language));
            const codePoint = yield* Joining.extender(code);
            const glyph = yield* Option.filter(font.face.glyph(codePoint), (held) => stated.length === 0 || stated.includes(held));
            const advance = yield* Option.liftPredicate(font.fromPosition(font.font.glyphHAdvance(glyph)) * font.character.size, Number.isGreaterThan(0));
            return { character: String.fromCodePoint(codePoint), advance };
        }),
    );
const elongating = (state: Justification) => (state.script.spacing === 'cursive' ? Option.all({ elongation: Kashida.elongation(state.paragraph), unit: extender(state) }) : Option.none());
const members = Function.memoize((set: Option.Option.Value<Row['before']>) => new Set(set.groups.flatMap((name) => Option.toArray(Schema.decodeOption(Joining.Group)(name))).map((group) => group.toIntegerValue())));
const matchesGroups = (groups: Row['before'], group: JoiningGroup) => Option.match(groups, { onNone: Function.constTrue, onSome: (set) => members(set).has(group.toIntegerValue()) !== set.except });
const lengthen = ({ shaped, words }: Pick<Justification, 'shaped' | 'words'>, chosen: readonly number[], inserted: string) => {
    const shifted = (offset: number, precedes: (cluster: number, offset: number) => boolean) => offset + inserted.length * chosen.filter((cluster) => precedes(cluster, offset)).length;
    const moved = ({ start, end }: Span) => Span.between(shifted(start, Number.isLessThan), shifted(end, Number.isLessThan));
    const text = chosen.reduceRight((inserting, cluster) => `${inserting.slice(0, cluster)}${inserted}${inserting.slice(cluster)}`, shaped.text);
    return {
        shifted,
        request: {
            text,
            span: moved(shaped.span),
            features: shaped.features.map(({ start = 0, end = shaped.text.length, ...feature }) => ({ ...feature, start: shifted(start, Number.isLessThanOrEqualTo), end: shifted(end, Number.isLessThan) })),
            kerns: shaped.kerns.map(({ index, length, ...row }) => ({ ...row, index: shifted(index, Number.isLessThanOrEqualTo), length: shifted(index + length, Number.isLessThan) - shifted(index, Number.isLessThanOrEqualTo) })),
        },
        words: new Segmentation({ text, breaks: [], words: words.overlapping(shaped.span).map((word) => ({ ...word, span: moved(word.span) })) }),
    };
};
const PROBES = Function.memoize((_: Segmentation) => new Map<number, boolean>());
const inserts = (shaped: ShapedText, words: Segmentation, word: Span, cluster: number, { character }: Extender) =>
    PROBES(words).getOrInsertComputed(cluster, () => {
        const base = shaped.reshape({ span: word, flags: [] });
        const { request } = lengthen({ shaped: base, words }, [cluster], character);
        const inserted = shaped.reshape({ ...request, flags: [], span: Span.between(word.start, word.end + character.length) });
        const kept = inserted.glyphs.flatMap((glyph) => (glyph.cluster === cluster ? [] : [{ ...Struct.omit(glyph, ['flags']), cluster: glyph.cluster > cluster ? glyph.cluster - character.length : glyph.cluster }]));
        return inserted.advance() > base.advance() && Equal.equals(base.glyphs.map(Struct.omit(['flags'])), kept);
    });
const candidates = (state: Justification, stage: Row['stage'], stretched: boolean) =>
    state.pipe(elongating, Option.toArray).flatMap(({ elongation, unit }) => {
        const { shaped, words, script } = state;
        const { layout } = shaped.font.face;
        const rows = elongation.places.filter((row) => row.stage === stage && Option.getOrElse(row.script, () => script.code) === script.code);
        const glyphs = new Map(shaped.clusters().map(({ span, glyphs: held }) => [span.start, held] as const));
        const takes = (word: Span, cluster: number) => {
            const held = glyphs.get(cluster) ?? [];
            return held.some(({ glyph, flags }) => flags.includes('SAFE_TO_INSERT_TATWEEL') || (stretched && layout.coverage(FontLayout.justificationAlternates).has(glyph))) || (held.length > 0 && inserts(shaped, words, word, cluster, unit));
        };
        const placed = (rows.length === 0 ? [] : words.overlapping(shaped.span)).flatMap(({ span }) => {
            const letters = Joining.groups(span.slice(shaped.text)).map(({ offset, group }, index) => ({ at: span.start + offset, group, index }));
            const found = Joining.joins(shaped.text, span).flatMap((join) => {
                const joined = letters.filter(({ at }) => join.contains(at));
                return Array.window(joined, 2).flatMap(([before, after], at) => {
                    const next = joined[at + 2]?.group;
                    const half = before.index < Math.floor((letters.length - 1) / 2) ? 'start' : 'end';
                    const matches = (row: Row) =>
                        matchesGroups(row.before, before.group) &&
                        matchesGroups(row.after, after.group) &&
                        Option.getOrElse(row.half, () => half) === half &&
                        Option.match(row.next, { onNone: Function.constTrue, onSome: Match.valueTags({ End: () => next === undefined, Letter: ({ groups }) => next !== undefined && matchesGroups(groups, next) }) });
                    return rows.filter(matches).map((row) => ({ cluster: after.at, rank: row.rank, distance: Option.contains(row.half, 'start') ? before.index : letters.length - 2 - before.index }));
                });
            });
            return Option.toArray(Array.findFirst(found.toSorted(BY_PLACE), ({ cluster }) => takes(span, cluster)));
        });
        return placed.toSorted(BY_RANK);
    });
const LINE = Function.memoize((state: Justification) => Map.groupBy(candidates(state, 'line', false), Struct.get('rank')));
const solve = ({ lower, upper, limit, fractional }: Elongation, places: number, units: Option.Option<number>) => {
    const most = Math.min(
        places,
        Option.getOrElse(limit, () => places),
    );
    const { count, length } = Option.match(units, {
        onNone: () => ({ count: most, length: lower }),
        onSome: (room) => {
            const fitting = Number.clamp(Math.floor(room / lower), { minimum: 0, maximum: most });
            const spread = Math.min(fitting, Math.ceil(room / upper));
            const whole = globalThis.Array.from({ length: fitting }, (_, index) => ({ count: index + 1, length: Math.min(upper, Math.floor(room / (index + 1))) }));
            return fractional ? { count: spread, length: Math.min(upper, room / spread) } : whole.reduce((best, tried) => (tried.count * tried.length > best.count * best.length ? tried : best), { count: 0, length: 0 });
        },
    });
    return { count, reach: count === 0 ? 0 : count * length, extenders: Math.ceil(length), scale: length / Math.ceil(length) };
};
const elongate = (state: Justification, elongation: Elongation, { unit, clusters, room }: { readonly unit: Extender; readonly clusters: readonly number[]; readonly room: Option.Option<number> }) => {
    const advance = state.shaped.advance();
    const limit = Option.map(room, (width) => width / state.paragraph.spacing.glyph.desired);
    const rounding = (width: number) => (elongation.fractional ? 0 : globalThis.Number.EPSILON * (2 * advance + Math.max(0, width)));
    const { count, extenders, scale } = solve(
        elongation,
        clusters.length,
        Option.map(limit, (width) => (width + rounding(width)) / unit.advance),
    );
    const chosen = Array.sort(clusters.slice(0, count), Order.Number);
    const lengthened = () => {
        const { shifted, request, words } = lengthen(state, chosen, unit.character.repeat(extenders));
        const scales = new Map([...state.scales.entries().map(([cluster, ratio]) => [shifted(cluster, Number.isLessThanOrEqualTo), ratio] as const), ...chosen.flatMap((cluster) => Array.makeBy(extenders, (index) => [shifted(cluster, Number.isLessThan) + index * unit.character.length, scale] as const))]);
        return state.reshape(request, { words, scales });
    };
    const elongated = count > 0 ? lengthened() : state;
    const gain = elongated.shaped.advance() - advance;
    return gain > 0 && !Option.exists(limit, (most) => gain > most + globalThis.Number.EPSILON * (advance + elongated.shaped.advance())) ? elongated.gain('kashida', gain) : state;
};

const Kashida = {
    elongation: ({ kashida }: Pick<ParagraphStyle, 'kashida'>) => Option.liftPredicate(kashida, ParagraphStyle.Kashida.isAnyOf(['Tatweel', 'Stretched'])),
    ranks: (paragraph: Pick<ParagraphStyle, 'kashida'>) => Option.toArray(Kashida.elongation(paragraph)).flatMap(({ places }) => Array.dedupe(places.flatMap((row) => (row.stage === 'line' ? [row.rank] : [])))),
    prepare: (state: Justification) => elongating(state).pipe(Option.match({ onNone: () => state, onSome: ({ elongation, unit }) => elongate(state, elongation, { unit, clusters: candidates(state, 'text', false).map(Struct.get('cluster')), room: Option.none() }) })),
    opportunities: (state: Justification, rank: number) =>
        state.pipe(elongating, Option.toArray).map(({ elongation, unit }) => {
            const alternating = FontLayout.justificationAlternates;
            const { layout } = state.shaped.font.face;
            const cap = Option.getOrElse(elongation.limit, () => Infinity);
            const { desired } = state.paragraph.spacing.glyph;
            const apply = (current: Justification, amount: number) => {
                const left = (held: Justification) => amount - (held.added.kashida - current.added.kashida) * desired;
                const stretching = elongation._tag === 'Stretched' ? candidates(current, 'line', true).filter((place) => place.rank === rank) : [];
                const { alternated, applied } = stretching.reduce(
                    (held, { cluster }) => {
                        const room = left(held.alternated);
                        const target = room > 0 && held.applied.size < cap ? held.alternated.shaped.glyphs.find((each) => each.cluster === cluster && layout.coverage(alternating).has(each.glyph)) : undefined;
                        const probes = target === undefined ? [] : Array.makeBy(Math.max(1, layout.alternates(alternating, target.glyph).length), (index) => held.alternated.applyFeature({ tag: alternating, value: index + 1, start: cluster, end: cluster + 1 }, room)).flatMap(Option.toArray);
                        return Array.match(probes, {
                            onEmpty: () => held,
                            onNonEmpty: (found) => {
                                const { next, gain } = Array.max(found, Order.mapInput(Order.Number, Struct.get('gain')));
                                return { alternated: next.gain('kashida', gain), applied: new Set([...held.applied, cluster]) };
                            },
                        });
                    },
                    { alternated: current, applied: new Set<number>() },
                );
                const alternates = alternated.shaped.features.flatMap(({ tag, value, start = 0, end = 0 }) => (tag === alternating && value > 0 && end - start === 1 ? [start] : []));
                const taken = alternated.words.words.filter(({ span }) => alternates.some((at) => span.contains(at)));
                const extending = (LINE(alternated).get(rank) ?? []).map(Struct.get('cluster')).filter((cluster) => alternates.includes(cluster) || !taken.some(({ span }) => span.contains(cluster)));
                const clusters = [...extending.filter((cluster) => !applied.has(cluster)).slice(0, cap - applied.size), ...extending.filter((cluster) => applied.has(cluster))];
                return elongate(alternated, { ...elongation, limit: Option.none() }, { unit, clusters, room: Option.some(Math.max(0, left(alternated))) });
            };
            return { mechanism: 'kashida' as const, capacity: solve(elongation, LINE(state).get(rank)?.length ?? 0, Option.some(Infinity)).reach * unit.advance * Math.max(0, desired), apply };
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kashida };
