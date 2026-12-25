import { StyleTag } from '@rasm/harfbuzz/types';
import { CodePointSetData, GeneralCategory } from '@rasm/icu/icu4x';
import { Array, Data, Function, Number, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Kashida } from '#/composition/kashida';
import type { Spacing } from '#/composition/spacing';
import { FontLayout } from '#/font/layout';
import { CharacterStyle } from '#/style/character';
import { ParagraphStyle } from '#/style/paragraph';
import { CursiveJoin } from '#/text/cursive-join';
import type { ScriptRun } from '#/text/script-run';
import type { Segmentation } from '#/text/segmentation';
import { ShapedText } from '#/text/shaped-text';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const F2DOT14 = 2 ** 14;
const SPACES = new Set(CodePointSetData.createGeneralCategoryGroup(GeneralCategory.SpaceSeparator.toGroup()).iterRanges());
const EXTENTS = { word: (base) => base.word, letter: (base) => base.slots.size * base.space, glyph: (base) => base.glyph } as const satisfies Record<keyof ParagraphStyle['spacing'], (base: Justification['base']) => number>;
const SPACE_RANKS: Record<ScriptRun['spacing'], (paragraph: ParagraphStyle) => Record<'word' | 'letter', readonly number[]>> = {
    block: ({ priority: { word, letter } }) => ({ word: [Math.max(word, letter)], letter: [Math.min(word, letter)] }),
    clustered: ({ priority: { word, letter } }) => ({ word: [Math.min(word, letter)], letter: [Math.max(word, letter)] }),
    cursive: ({ priority: { word }, kashida }) => ({ word: [kashida._tag === 'None' ? word : Option.getOrElse(kashida.wordRank, () => word)], letter: [] }),
    other: ({ priority: { word, letter } }) => ({ word: [word], letter: [letter] }),
};

// --- [TYPES] ---------------------------------------------------------------------------

type Item = { readonly shaped: ShapedText; readonly script: ScriptRun; readonly words: Segmentation };
type Feature = ShapedText['features'][number];
type Opportunity = { readonly mechanism: Mechanism; readonly capacity: number; readonly apply: (state: Justification, amount: number) => Justification };
type Mechanism = typeof Mechanism.Type;
type Settled = Item & { readonly paragraph: ParagraphStyle; readonly scales: ReadonlyMap<number, number>; readonly lead: number; readonly added: Record.ReadonlyRecord<Mechanism, number> };

const Mechanism = Schema.Literals([...Struct.keys(ParagraphStyle.fields.priority.schema.fields), 'kashida']);
class Justification extends Data.Class<Settled & { readonly kashida: Option.Option<Kashida>; readonly base: { readonly advance: number; readonly word: number; readonly slots: ReadonlySet<number>; readonly space: number; readonly glyph: number } }> {
    static readonly unadded = Struct.Record(Mechanism.literals, 0);
    static readonly measure = (item: Item, paragraph: ParagraphStyle, spacing: Spacing) => {
        const plan = spacing.plan(item, { line: item.shaped.span, bounds: Span.of(item.shaped.text) });
        const open = prepare(item, paragraph, plan);
        const width = open.width();
        const closed = (ending: readonly Feature[]) => (plan.enclosed.length === plan.kerns.length && ending.length === 0 ? width : prepare(item, paragraph, { ...plan, features: [...plan.features, ...ending], kerns: plan.enclosed }).width());
        const ended = closed(plan.end.trimmed);
        const room = (sign: number) => Record.map(open.ranks(), (ranks, mechanism) => Number.sumAll(ranks.flatMap((rank) => OPPORTUNITIES[mechanism](open, sign, rank)).map(Struct.get('capacity'))));
        return {
            width,
            capacity: { stretch: room(1), shrink: room(-1) },
            edges: {
                start: (first: boolean) => Array.match(plan.start(first), { onEmpty: () => 0, onNonEmpty: (opening) => width - prepare(item, paragraph, { ...plan, features: [...plan.features, ...opening] }).width() }),
                end: { removed: width - ended, released: plan.end.released.length === 0 ? 0 : ended - closed(plan.end.released) },
            },
        };
    };
    static readonly justify = (items: Array.NonEmptyReadonlyArray<Item>, paragraph: ParagraphStyle, { spacing, width, justified, start, end }: { readonly spacing: Spacing; readonly width: number; readonly justified: boolean; readonly start: Option.Option<boolean>; readonly end: boolean }) => {
        const line = Span.between(Array.headNonEmpty(items).shaped.span.start, Array.lastNonEmpty(items).shaped.span.end);
        const lineup = Array.map(items, (item, index) => {
            const plan = spacing.plan(item, { line, bounds: line });
            const opening = index === 0 ? Option.toArray(start).flatMap(plan.start) : [];
            return { ends: Record.map(plan.end, (ending) => (index === items.length - 1 && end ? ending : [])), set: (ending: readonly Feature[]) => prepare(item, paragraph, { ...plan, features: [...plan.features, ...opening, ...ending] }) };
        });
        const natural = Array.map(lineup, ({ ends, set }) => set(ends.trimmed));
        const { ends, set } = Array.lastNonEmpty(lineup);
        const unjustified = ends.released.length > 0 && width < lineWidth(natural) ? Array.append(Array.initNonEmpty(natural), set(ends.released)) : natural;
        const order = justified || width < lineWidth(unjustified) ? Array.dedupeAdjacent(unjustified.flatMap((state) => Record.values(state.ranks()).flat()).toSorted(Order.Number)) : [];
        const sharedStates = order.reduce<Array.NonEmptyReadonlyArray<Justification>>((states, rank) => share(states, rank, width), unjustified);
        const residual = width - lineWidth(sharedStates);
        const spaces = Math.sumPrecise(sharedStates.map(({ base }) => base.word));
        const expandedStates = justified && residual > 0 && spaces > 0 ? Array.map(sharedStates, (state) => state.gain('word', (residual * state.base.word) / spaces)) : sharedStates;
        const finished = Array.map(expandedStates, (state) => state.finish());
        return { runs: finished, addedWidths: Record.map(Justification.unadded, (_, mechanism) => Math.sumPrecise(finished.map(({ added }) => added[mechanism]))) };
    };

    ranks(): Record.ReadonlyRecord<Mechanism, readonly number[]> {
        const { script, shaped, paragraph, kashida } = this;
        return {
            ...SPACE_RANKS[script.spacing](paragraph),
            glyph: [paragraph.priority.glyph],
            alternates: Option.isSome(alternate(shaped.font.character)) ? [paragraph.priority.alternates] : [],
            ligatures: paragraph.ligatures.length === 0 ? [] : [paragraph.priority.ligatures],
            kashida: Option.match(kashida, { onNone: () => [], onSome: Struct.get('ranks') }),
        };
    }
    widths() {
        const { base, paragraph, added } = this;
        return Record.map(EXTENTS, (extent, axis) => extent(base) * paragraph.spacing[axis].desired + added[axis]);
    }
    width() {
        const { word, letter, glyph } = this.widths();
        return this.base.advance + word - this.base.word + letter + glyph - this.base.glyph;
    }
    reshape(request: Parameters<ShapedText['reshape']>[0], change: Partial<Pick<Justification, 'words' | 'scales'>> = {}): Justification {
        return settle({ ...this, ...change, shaped: this.shaped.reshape(request) });
    }
    applyFeature(feature: Feature, limit: number) {
        const next = this.reshape({ features: [...this.shaped.features, feature] });
        const lineGain = next.width() - this.width();
        const fits = lineGain * Math.sign(limit) > 0 && Math.abs(lineGain) <= Math.abs(limit) + roundingOf(this, next);
        return fits ? Option.some({ next, gain: next.base.advance - this.base.advance, lineGain }) : Option.none();
    }
    gain(mechanism: Mechanism, width: number) {
        return new Justification({ ...this, added: { ...this.added, [mechanism]: this.added[mechanism] + width } });
    }
    widen(target: number): Justification {
        const { face, character, synthesis } = this.shaped.font;
        const tolerance = character.size / face.unitsPerEm;
        const miss = target - this.base.glyph;
        const axis = Math.abs(miss) > tolerance ? face.axes.find(({ tag }) => tag === StyleTag.WIDTH) : undefined;
        const evaluate = (coordinate: number) => ({ coordinate, state: this.reshape({ font: face.at(CharacterStyle.make({ ...character, variations: { ...character.variations, [StyleTag.WIDTH]: coordinate } }), synthesis) }) });
        const search = (near: ReturnType<typeof evaluate>, far: ReturnType<typeof evaluate>, resolution: (coordinate: number) => number): Justification => {
            const middle = evaluate((near.coordinate + far.coordinate) / 2);
            const off = middle.state.base.glyph - target;
            const isSettled = Math.abs(off) <= tolerance || Math.abs(far.coordinate - near.coordinate) <= resolution(middle.coordinate);
            const nearest = () =>
                Array.min(
                    [near, middle, far],
                    Order.mapInput(Order.Number, ({ state }: typeof middle) => Math.abs(state.base.glyph - target)),
                ).state;
            const [low, high] = Math.sign(miss) * off < 0 ? [middle, far] : [near, middle];
            return isSettled ? nearest() : search(low, high, resolution);
        };
        return UndefinedOr.match(axis, {
            onUndefined: () => this,
            onDefined: ({ min, max, default: origin }) => {
                const value = face.coordinates(character)[StyleTag.WIDTH] ?? origin;
                const bound = evaluate(miss > 0 ? max : min);
                return Math.sign(miss) * (bound.state.base.glyph - target) > 0 ? search({ coordinate: value, state: this }, bound, (coordinate) => (coordinate < origin ? origin - min : max - origin) / F2DOT14) : bound.state;
            },
        });
    }
    finish() {
        const { spacing } = this.paragraph;
        const measured = this.widths();
        const { base, shaped } = this.widen(measured.glyph);
        const scale = ratio(measured.glyph, base.glyph, 1);
        const wordRatio = ratio(measured.word, base.word, spacing.word.desired);
        const slot = ratio(measured.letter, base.slots.size, 0);
        const [, glyphs] = Array.mapAccum(shaped.glyphs, { cluster: 0, addedAdvance: 0 }, (previous, each, index) => {
            const scaled = rescaled(each, scale);
            const letter = isLetter(shaped.text, each);
            const separating = isWordSpace(shaped.text, each.cluster) ? wordRatio : 1;
            const xAdvance = each.xAdvance * (letter ? scale : separating) + (base.slots.has(index) ? slot : 0);
            return each.xAdvance === 0 || each.class === 'MARK'
                ? ([previous, { ...scaled, xOffset: scaled.xOffset - (each.cluster >= previous.cluster ? previous.addedAdvance : 0) }] as const)
                : ([
                      { cluster: each.cluster, addedAdvance: xAdvance - each.xAdvance * scale },
                      { ...scaled, xAdvance },
                  ] as const);
        });
        return {
            shaped: new ShapedText({ ...shaped, glyphs }),
            ratios: { word: ratio(measured.word, this.base.word, spacing.word.desired), letter: ratio(slot, base.space, spacing.letter.desired), glyph: ratio(measured.glyph, this.base.glyph, spacing.glyph.desired) },
            added: { ...this.added, word: measured.word - this.base.word, letter: measured.letter, glyph: measured.glyph - this.base.glyph },
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ratio = (value: number, divisor: number, fallback: number) => Option.getOrElse(Number.divide(value, divisor), () => fallback);
const alternate = ({ features }: CharacterStyle) => Option.filter(Record.get(features, FontLayout.justificationAlternates), Number.isGreaterThan(0));
const rescaled = (glyph: ShapedText['glyphs'][number], factor: number): ShapedText['glyphs'][number] => ({ ...glyph, xOffset: glyph.xOffset * factor, scale: { ...glyph.scale, x: glyph.scale.x * factor } });
const isWordSpace = (text: string, cluster: number) => CharacterStyle.separators.has(text.codePointAt(cluster) ?? 0);
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && !SPACES.has(text.codePointAt(cluster) ?? 0);
const lineWidth = (line: Array.NonEmptyReadonlyArray<Justification>) => Math.sumPrecise(line.map((state) => state.width()));
const roundingOf = (before: Justification, after: Justification) => globalThis.Number.EPSILON * (Math.abs(before.width()) + Math.abs(after.width()));
const settle = ({ shaped: raw, scales, lead, ...fields }: Settled): Justification => {
    const { text, span, font } = raw;
    const { script, words, paragraph } = fields;
    const placeGlyph = (glyph: ShapedText['glyphs'][number], index: number) => {
        const scale = scales.get(glyph.cluster) ?? 1;
        const scaled = rescaled(glyph, scale);
        const before = index === 0 ? lead : 0;
        return { ...scaled, xAdvance: glyph.xAdvance * scale + before, xOffset: scaled.xOffset + before };
    };
    const shaped = scales.size === 0 && lead === 0 ? raw : new ShapedText({ ...raw, glyphs: raw.glyphs.map(placeGlyph) });
    const { glyphs } = shaped;
    const { min, desired, max } = paragraph.spacing.letter;
    const hasLetterSpacing = (min !== 0 || desired !== 0 || max !== 0) && SPACE_RANKS[script.spacing](paragraph).letter.length > 0;
    const letters = glyphs.flatMap((glyph, index) => (isLetter(text, glyph) ? [{ index, cluster: glyph.cluster, advance: glyph.xAdvance }] : []));
    const unbroken = hasLetterSpacing ? words.wordsIn(span).flatMap((word) => (word.kind === 'number' ? [word.span] : CursiveJoin.of(text, word.span).map(Struct.get('span')))) : [];
    const slots = (hasLetterSpacing ? Array.window(letters, 2) : []).filter(([before, after]) => !unbroken.some((range) => range.contains(before.cluster) && range.contains(after.cluster)));
    return new Justification({
        ...fields,
        scales,
        lead,
        shaped,
        kashida: Kashida.of({ shaped, words, script, paragraph }),
        base: { advance: shaped.advance(), word: Math.sumPrecise(glyphs.flatMap(({ cluster, xAdvance }) => (isWordSpace(text, cluster) ? [xAdvance] : []))), slots: new Set(slots.map(([{ index }]) => index)), space: hasLetterSpacing ? font.advance(0x20) : 0, glyph: Math.sumPrecise(letters.map(Struct.get('advance'))) },
    });
};
const share = (states: Array.NonEmptyReadonlyArray<Justification>, rank: number, width: number): Array.NonEmptyReadonlyArray<Justification> => {
    const before = lineWidth(states);
    const slack = width - before;
    const sign = Math.sign(slack);
    const opportunities = Array.map(states, (state) => {
        const offered = Record.collect(state.ranks(), (mechanism, ranks) => (ranks.includes(rank) ? OPPORTUNITIES[mechanism](state, sign, rank) : [])).flat();
        const [stretching, reshaping] = Array.partition(
            offered.filter(({ capacity }) => capacity > 0),
            Result.liftPredicate(({ mechanism }: Opportunity) => mechanism in EXTENTS, Function.identity),
        );
        return { stretching, reshaping };
    });
    const room = (kind: 'stretching' | 'reshaping') => Math.sumPrecise(opportunities.flatMap((offer) => offer[kind].map(Struct.get('capacity'))));
    const shared = room('stretching');
    const total = shared + room('reshaping');
    const target = Math.min(Math.abs(slack), total);
    const reshaped = Array.zipWith(states, opportunities, (state, { reshaping }) =>
        reshaping.reduce((prior, { capacity, apply }) => {
            const amount = (target * capacity) / total;
            const next = apply(prior, amount);
            const gain = sign * (next.width() - prior.width());
            return gain > 0 && gain <= amount + roundingOf(prior, next) ? next : prior;
        }, state),
    );
    const rest = Math.max(0, target - Math.abs(lineWidth(reshaped) - before));
    return Array.zipWith(reshaped, opportunities, (state, { stretching }) => stretching.reduce((current, { capacity, apply }) => apply(current, Math.min(capacity, (rest * capacity) / shared)), state));
};
const TOGGLES = Function.memoize(({ shaped, words, paragraph }: Justification) =>
    words.wordsIn(shaped.span).flatMap(({ span: { start, end } }) => {
        const word = shaped.slice(Span.between(start, end));
        const advance = word.advance();
        return Array.cartesian(paragraph.ligatures, [0, 1]).map(([tag, value]) => {
            const feature = { tag, value, start, end };
            return { feature, change: word.reshape({ features: [...word.features, feature] }).advance() - advance };
        });
    }),
);
const OPPORTUNITIES: Record<Mechanism, (state: Justification, sign: number, rank: number) => readonly Opportunity[]> = {
    ...Record.map(EXTENTS, (extent, axis) => ({ paragraph, base }: Justification, sign: number): readonly Opportunity[] => {
        const { min, desired, max } = paragraph.spacing[axis];
        return [{ mechanism: axis, capacity: extent(base) * (sign > 0 ? max - desired : desired - min), apply: (current, amount) => current.gain(axis, sign * amount) }];
    }),
    alternates: (state, sign) =>
        Option.toArray(sign > 0 ? alternate(state.shaped.font.character) : Option.none()).map((value) => {
            const feature = { tag: FontLayout.justificationAlternates, value };
            return {
                mechanism: 'alternates',
                capacity: Option.match(state.applyFeature(feature, Infinity), { onNone: () => 0, onSome: Struct.get('lineGain') }),
                apply: (current, amount) => Option.match(current.applyFeature(feature, amount), { onNone: () => current, onSome: ({ next, gain }) => next.gain('alternates', gain) }),
            };
        }),
    ligatures: (state, sign) => {
        const toggles = TOGGLES(state)
            .filter(({ change }) => sign * change > 0)
            .toSorted(Order.mapInput(Order.Number, ({ change }) => -sign * change));
        return [
            {
                mechanism: 'ligatures',
                capacity: Math.sumPrecise(toggles.map(({ change }) => sign * change)),
                apply: (current, amount) => toggles.reduce((applied, { feature }) => Option.match(applied.applyFeature(feature, sign * (amount - Math.abs(applied.width() - current.width()))), { onNone: () => applied, onSome: ({ next, gain }) => next.gain('ligatures', gain) }), current),
            },
        ];
    },
    kashida: ({ kashida }, sign, rank) => (sign > 0 ? Option.toArray(kashida).map((elongation) => elongation.opportunity(rank)) : []),
};
const prepare = ({ shaped, script, words }: Item, paragraph: ParagraphStyle, { features, kerns, lead }: Pick<ReturnType<Spacing['plan']>, 'features' | 'kerns' | 'lead'>): Justification => {
    const state = settle({ script, words, paragraph, scales: new Map(), lead: lead * shaped.size, added: Justification.unadded, shaped: features.length + kerns.length === 0 ? shaped : shaped.reshape({ features: [...shaped.features, ...features], kerns: [...kerns, ...shaped.kerns] }) });
    return Option.match(state.kashida, { onNone: () => state, onSome: (kashida) => kashida.prepare(state) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Justification };
