import { CodePointMapData8, CodePointSetData, type JoiningGroup, JoiningType, Script, ScriptWithExtensions } from '@rasm/icu/icu4x';
import { Array, Data, Equal, Function, Match, Number, Option, Order, Record, Result, Struct } from 'effect';
import type { Justification } from '#/composition/justification';
import type { FontInstance } from '#/font/instance';
import { FontLayout } from '#/font/layout';
import { ParagraphStyle } from '#/style/paragraph';
import { CursiveJoin } from '#/text/cursive-join';
import { Segmentation } from '#/text/segmentation';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const EXTENSIONS = new ScriptWithExtensions().asBorrowed;

const BY_PLACE = Order.Struct({ rank: Order.Number, distance: Order.Number });
const BY_RANK = Order.Struct({ rank: Order.Number, cluster: Order.flip(Order.Number) });
const BY_REACH = Order.mapInput(Order.Number, ({ count, length }: { readonly count: number; readonly length: number }) => count * length);

// --- [TYPES] ---------------------------------------------------------------------------

type Elongation = Extract<ParagraphStyle['kashida'], { readonly _tag: 'Tatweel' | 'Stretched' }>;
type Row = Elongation['places'][number];

class Kashida extends Data.Class<Pick<Justification, 'shaped' | 'words' | 'script'> & { readonly elongation: Elongation; readonly unit: { readonly character: string; readonly advance: number }; readonly desired: number }> {
    static readonly of = ({ shaped, words, script, paragraph }: Pick<Justification, 'shaped' | 'words' | 'script' | 'paragraph'>): Option.Option<Kashida> =>
        Option.liftPredicate(paragraph.kashida, elongates).pipe(
            Option.filter(() => script.spacing === 'cursive'),
            Option.zipWith(extender(shaped.font, script.code), (elongation, unit) => new Kashida({ shaped, words, script, elongation, unit, desired: paragraph.spacing.glyph.desired })),
        );

    get ranks(): readonly number[] {
        return PLACES(this).keys().toArray();
    }

    clusters(rank: number): readonly number[] {
        return (PLACES(this).get(rank) ?? []).map(Struct.get('cluster'));
    }

    places(stage: Row['stage'], stretched = false) {
        const { shaped, words, script, elongation } = this;
        const { rows, pairs } = ROWS(elongation).getOrInsertComputed(script.code, (code) => {
            const staged = Map.groupBy(
                elongation.places.filter((row) => Option.getOrElse(row.script, () => code) === code),
                Struct.get('stage'),
            );
            return Record.map({ text: staged.get('text'), line: staged.get('line') }, (stageRows = []) => ({ rows: stageRows, pairs: new Map() }));
        })[stage];
        return (rows.length === 0 ? [] : words.overlapping(shaped.span))
            .flatMap(({ span }) =>
                Option.toArray(
                    Array.findFirst(
                        pairs.getOrInsertComputed(span.slice(shaped.text), (word) => pairsOf(word, rows)),
                        ({ offset, rank }) => Option.liftPredicate({ rank, cluster: span.start + offset }, ({ cluster }) => this.#takes(span, cluster, stretched)),
                    ),
                ),
            )
            .toSorted(BY_RANK);
    }

    prepare(state: Justification): Justification {
        const { lower, limit } = this.elongation;
        const clusters = this.places('text').map(Struct.get('cluster'));
        return this.#lengthen(state, clusters.slice(0, Option.getOrUndefined(limit)), { length: lower, most: Infinity });
    }

    opportunity(rank: number) {
        const { elongation, unit, desired } = this;
        const cap = Option.getOrElse(elongation.limit, () => Infinity);
        return {
            mechanism: 'kashida' as const,
            capacity: Math.min(cap, this.clusters(rank).length) * elongation.upper * unit.advance * Math.max(0, desired),
            apply: (current: Justification, amount: number): Justification => {
                const left = (state: Justification) => amount - (state.added.kashida - current.added.kashida) * desired;
                const { alternated, applied } = this.#alternate(current, rank, left);
                const alternates = alternated.shaped.features.flatMap(({ tag, value, start = 0, end = 0 }) => (tag === FontLayout.justificationAlternates && value > 0 && end - start === 1 ? [start] : []));
                const alternatedWords = alternated.words.words.filter(({ span }) => alternates.some((offset) => span.contains(offset)));
                const [extended, open] = Array.partition(
                    Option.toArray(alternated.kashida)
                        .flatMap((kashida) => kashida.clusters(rank))
                        .filter((cluster) => alternates.includes(cluster) || !alternatedWords.some(({ span }) => span.contains(cluster))),
                    Result.liftPredicate((cluster: number) => applied.has(cluster), Function.identity),
                );
                return this.#fill(alternated, [...open.slice(0, cap - applied.size), ...extended], Math.max(0, left(alternated)));
            },
        };
    }

    #takes(word: Span, cluster: number, stretched: boolean) {
        const { shaped } = this;
        const clusterGlyphs = shaped.glyphs.filter((glyph) => glyph.cluster === cluster);
        return clusterGlyphs.some(({ glyph, flags }) => flags.includes('SAFE_TO_INSERT_TATWEEL') || (stretched && isAlternated(shaped.font, glyph))) || (clusterGlyphs.length > 0 && this.#inserts(word, cluster));
    }

    #inserts(word: Span, cluster: number) {
        const { words, shaped, unit } = this;
        return PROBES(words).getOrInsertComputed(cluster, () => {
            const base = shaped.reshape({ span: word, flags: [] });
            const inserted = base.reshape({ ...lengthen({ shaped: base, words }, [cluster], unit.character).request, span: Span.between(word.start, word.end + unit.character.length) });
            const otherGlyphs = inserted.glyphs.flatMap((glyph) => (glyph.cluster === cluster ? [] : [{ ...Struct.omit(glyph, ['flags']), cluster: glyph.cluster > cluster ? glyph.cluster - unit.character.length : glyph.cluster }]));
            return inserted.advance() > base.advance() && Equal.equals(base.glyphs.map(Struct.omit(['flags'])), otherGlyphs);
        });
    }

    #alternate(current: Justification, rank: number, left: (state: Justification) => number) {
        const { elongation } = this;
        const { layout } = this.shaped.font.face;
        const cap = Option.getOrElse(elongation.limit, () => Infinity);
        const places =
            elongation._tag === 'Stretched'
                ? Option.toArray(current.kashida)
                      .flatMap((kashida) => kashida.places('line', true))
                      .filter((place) => place.rank === rank)
                : [];
        return places.reduce(
            (progress, { cluster }) => {
                const room = progress.applied.size < cap ? left(progress.alternated) : 0;
                const target = room > 0 ? progress.alternated.shaped.glyphs.find((each) => each.cluster === cluster && isAlternated(this.shaped.font, each.glyph)) : undefined;
                const probes = target === undefined ? [] : Array.makeBy(Math.max(1, layout.alternates(FontLayout.justificationAlternates, target.glyph).length), (index) => progress.alternated.applyFeature({ tag: FontLayout.justificationAlternates, value: index + 1, start: cluster, end: cluster + 1 }, room));
                return Array.match(Array.getSomes(probes), {
                    onEmpty: () => progress,
                    onNonEmpty: (candidates) => {
                        const { next, gain } = Array.max(candidates, Order.mapInput(Order.Number, Struct.get('gain')));
                        return { alternated: next.gain('kashida', gain), applied: progress.applied.union(new Set([cluster])) };
                    },
                });
            },
            { alternated: current, applied: new Set<number>() },
        );
    }

    #fill(state: Justification, clusters: readonly number[], room: number) {
        const { elongation, unit, desired } = this;
        const { lower, upper, fractional } = elongation;
        const most = room / desired;
        const units = (most + (fractional ? 0 : globalThis.Number.EPSILON * (2 * state.base.advance + most))) / unit.advance;
        const fitting = Number.clamp(Math.floor(units / lower), { minimum: 0, maximum: clusters.length });
        const spread = Math.min(fitting, Math.ceil(units / upper));
        const { count, length } = fractional
            ? { count: spread, length: Math.min(upper, units / spread) }
            : Array.max(
                  Array.makeBy(fitting + 1, (tried) => ({ count: tried, length: Math.min(upper, Math.floor(units / tried)) })),
                  BY_REACH,
              );
        return this.#lengthen(state, clusters.slice(0, count), { length, most });
    }

    #lengthen(state: Justification, clusters: readonly number[], { length, most }: { readonly length: number; readonly most: number }): Justification {
        const { character } = this.unit;
        const extenders = Math.ceil(length);
        const ordered = Array.sort(clusters, Order.Number);
        const lengthened = () => {
            const { shifted, request, words } = lengthen(state, ordered, character.repeat(extenders));
            const scales = new Map([...state.scales.entries().map(([cluster, ratio]) => [shifted(cluster + 1) - 1, ratio] as const), ...ordered.flatMap((cluster) => Array.makeBy(extenders, (index) => [shifted(cluster) + index * character.length, length / extenders] as const))]);
            return state.reshape(request, { words, scales });
        };
        const next = ordered.length === 0 ? state : lengthened();
        const gain = next.base.advance - state.base.advance;
        return gain > 0 && gain <= most + globalThis.Number.EPSILON * (state.base.advance + next.base.advance) ? next.gain('kashida', gain) : state;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const EXTENDERS = Function.memoize((_: FontInstance) => new Map<string, Option.Option<Kashida['unit']>>());
const PLACES = Function.memoize((kashida: Kashida) => Map.groupBy(kashida.places('line'), Struct.get('rank')));
const PROBES = Function.memoize((_: Segmentation) => new Map<number, boolean>());
const ROWS = Function.memoize((_: Elongation) => new Map<string, Record.ReadonlyRecord<Row['stage'], { readonly rows: readonly Row[]; readonly pairs: Map<string, ReturnType<typeof pairsOf>> }>>());

const elongates = ParagraphStyle.Kashida.isAnyOf(['Tatweel', 'Stretched']);
const isAlternated = ({ face: { layout } }: FontInstance, glyph: number) => layout.coverage(FontLayout.justificationAlternates).has(glyph);

const extender = (font: FontInstance, script: string) =>
    EXTENDERS(font).getOrInsertComputed(script, (code) =>
        Option.gen(function* () {
            const extenderGlyphs = font.face.handle.extenderGlyphs(code, Option.getOrUndefined(font.character.language));
            const icuScript = yield* Option.fromNullishOr(Script.tryFromStr(code));
            const codePoint = yield* Array.findFirst(CodePointMapData8.createJoiningType().iterRangesForValue(JoiningType.JoinCausing.toIntegerValue()), (point) => CodePointSetData.extenderForChar(point) && EXTENSIONS.hasScript(point, icuScript.toIntegerValue()));
            const glyph = yield* Option.filter(font.face.glyph(codePoint), (candidate) => extenderGlyphs.length === 0 || extenderGlyphs.includes(candidate));
            const advance = yield* Option.liftPredicate(font.fromPosition(font.font.glyphHAdvance(glyph)) * font.character.size, Number.isGreaterThan(0));
            return { character: String.fromCodePoint(codePoint), advance };
        }),
    );

const holds = (groups: Row['before'], group: JoiningGroup) => Option.match(groups, { onNone: Function.constTrue, onSome: (set) => CursiveJoin.groups(set.groups).has(group) !== set.except });

const pairsOf = (word: string, rows: readonly Row[]) => {
    const joins = CursiveJoin.of(word);
    const last = Number.sumAll(joins.map(({ letters }) => letters.length)) - 1;
    const [, matches] = Array.mapAccum(joins, 0, (opening, { letters }) => {
        const matched = Array.window(letters, 2).flatMap(([before, after], index) => {
            const next = letters[index + 2]?.group;
            const position = opening + index;
            const half = position < Math.floor(last / 2) ? 'start' : 'end';
            return rows
                .filter(
                    (row) =>
                        holds(row.before, before.group) &&
                        holds(row.after, after.group) &&
                        Option.getOrElse(row.half, () => half) === half &&
                        Option.match(row.next, { onNone: Function.constTrue, onSome: Match.valueTags({ End: () => next === undefined, Letter: ({ groups }) => next !== undefined && holds(groups, next) }) }),
                )
                .map((row) => ({ offset: after.offset, rank: row.rank, distance: Option.contains(row.half, 'start') ? position : last - 1 - position }));
        });
        return [opening + letters.length, matched] as const;
    });
    return matches.flat().toSorted(BY_PLACE);
};

const lengthen = ({ shaped, words }: Pick<Justification, 'shaped' | 'words'>, clusters: readonly number[], inserted: string) => {
    const shifted = (offset: number) => offset + inserted.length * clusters.filter(Number.isLessThan(offset)).length;
    const shiftSpan = ({ start, end }: Span) => Span.between(shifted(start), shifted(end));
    const text = Array.zipWith([0, ...clusters], [...clusters, shaped.text.length], (start, end) => shaped.text.slice(start, end)).join(inserted);
    return {
        shifted,
        request: {
            text,
            span: shiftSpan(shaped.span),
            features: shaped.features.map(({ start = 0, end = shaped.text.length, ...feature }) => ({ ...feature, start: shifted(start + 1) - 1, end: shifted(end) })),
            kerns: shaped.kerns.map(({ index, length, ...row }) => ({ ...row, index: shifted(index + 1) - 1, length: shifted(index + length) - shifted(index + 1) + 1 })),
        },
        words: new Segmentation({ text, breaks: [], words: words.overlapping(shaped.span).map((word) => ({ ...word, span: shiftSpan(word.span) })) }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kashida };
