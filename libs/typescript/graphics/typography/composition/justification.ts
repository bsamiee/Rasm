import { Array, Data, Function, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { Feature } from 'harfbuzzjs';
import { Kashida } from '#/composition/kashida';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { Variations } from '#/font/variations';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { ParagraphStyle } from '#/style/paragraph';
import { CharacterClass } from '#/text/character-class';
import type { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import type { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Mechanism = typeof Mechanism.Type;
type Class = typeof CharacterClass.Type;
type Spacing = keyof ParagraphStyle['spacing'];
type Item = {
    readonly face: Face;
    readonly font: ReturnType<typeof Variations.font>;
    readonly synthesis: typeof Face.Synthesis.Type;
    readonly run: typeof ShapedText.Run.Type;
    readonly style: CharacterStyle;
    readonly script: ScriptRun;
    readonly words: Words;
};
type Lever = { readonly mechanism: Mechanism; readonly capacity: number; readonly continuous: boolean; readonly take: (state: Justification, amount: number) => Justification };
type Probe = { readonly coordinate: number; readonly state: Justification };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEPARATORS = new Set([0x20, 0xa0, 0x13_61, 0x1_01_00, 0x1_01_01, 0x1_03_9f, 0x1_09_1f]);
const SPACE_SEPARATOR = /^\p{Zs}$/u;
const TOGGLES = [0, 1] as const;
const F2DOT14 = 2 ** 14;
const WIDTHS = ['halt', 'hwid', 'palt', 'pwid', 'qwid', 'twid', 'valt', 'vhal', 'vpal'];
const COLLAPSE: Partial<Record<Class, { readonly beside: number; readonly after: ReadonlySet<Class> }>> = {
    opening: { beside: -1, after: new Set(['opening', 'middle-dot', 'ideographic-space', 'closing', 'narrow-opening']) },
    closing: { beside: 1, after: new Set(['closing', 'middle-dot', 'ideographic-space', 'narrow-closing']) },
};
const AUTOSPACE: Partial<Record<Class, ReadonlySet<Class>>> = { ideograph: new Set(['letter', 'numeral']), letter: new Set(['ideograph']), numeral: new Set(['ideograph']) };
const BY_SPAN_START = Order.mapInput(Order.Number, (span: Span) => span.start);
const BY_GAIN = Order.flip(Order.mapInput(Order.Number, ({ gain }: { readonly gain: number }) => gain));
const EXTENTS = {
    word: (base) => base.word,
    letter: (base) => base.slots.size * base.space,
    glyph: (base) => base.glyph,
} as const satisfies Record<Spacing, (base: Justification['base']) => number>;
const CATEGORIES = {
    block: { spaces: ({ priority: { word, letter } }) => ({ word: [Math.max(word, letter)], letter: [Math.min(word, letter)] }), kashida: () => [], prepare: Function.identity },
    clustered: { spaces: ({ priority: { word, letter } }) => ({ word: [Math.min(word, letter)], letter: [Math.max(word, letter)] }), kashida: () => [], prepare: Function.identity },
    cursive: {
        spaces: ({ priority, kashida }) => ({
            word: [
                Option.liftPredicate(kashida, ParagraphStyle.fields.kashida.schema.elongated).pipe(
                    Option.flatMap(Struct.get('words')),
                    Option.getOrElse(() => priority.word),
                ),
            ],
            letter: [],
        }),
        kashida: Kashida.ranks,
        prepare: Kashida.prepare,
    },
    other: { spaces: ({ priority: { word, letter } }) => ({ word: [word], letter: [letter] }), kashida: () => [], prepare: Function.identity },
} as const satisfies Record<
    ScriptRun['spacing'],
    {
        readonly spaces: (paragraph: ParagraphStyle) => Record<'word' | 'letter', readonly number[]>;
        readonly kashida: (paragraph: ParagraphStyle) => readonly number[];
        readonly prepare: (state: Justification) => Justification;
    }
>;

// --- [MODELS] --------------------------------------------------------------------------

const Mechanism = Schema.Literals([...Struct.keys(ParagraphStyle.fields.priority.schema.fields), 'kashida']);
class Justification extends Data.Class<
    Item & {
        readonly paragraph: ParagraphStyle;
        readonly shaped: ShapedText;
        readonly base: { readonly word: number; readonly slots: ReadonlySet<number>; readonly space: number; readonly glyph: number };
        readonly scales: ReadonlyMap<number, number>;
        readonly added: Record.ReadonlyRecord<Mechanism, number>;
        readonly amounts: Record.ReadonlyRecord<Spacing, number>;
    }
> {
    static readonly Mechanism = Mechanism;
    static readonly capacity = (item: Item, paragraph: ParagraphStyle): Record.ReadonlyRecord<Mechanism, { readonly stretch: number; readonly shrink: number }> => {
        const state = prepare(item, paragraph, { within: extent([item]), reach: item.run.text.length });
        const held = Array.dedupe(state.pipe(ranks, Record.values).flat());
        const pulled = Record.map({ stretch: true, shrink: false }, (stretching) => held.flatMap((rank) => levers(state, stretching, rank)));
        return Record.map(Struct.Record(Mechanism.literals, 0), (_, mechanism) => Record.map(pulled, (direction) => Math.sumPrecise(direction.filter((lever) => lever.mechanism === mechanism).map(Struct.get('capacity')))));
    };
    static readonly measureWidth = (items: Array.NonEmptyReadonlyArray<Item>, paragraph: ParagraphStyle) => lineWidth(Array.map(items, (item) => prepare(item, paragraph, { within: extent(items), reach: item.run.text.length })));
    static readonly justify = (items: Array.NonEmptyReadonlyArray<Item>, paragraph: ParagraphStyle, { width, justified }: { readonly width: number; readonly justified: boolean }) => {
        const within = extent(items);
        const unjustified = Array.map(items, (item) => prepare(item, paragraph, { within, reach: within.end }));
        const order = Array.dedupe(unjustified.flatMap((state) => state.pipe(ranks, Record.values).flat()).toSorted(Order.Number));
        const fitted =
            justified || width < lineWidth(unjustified)
                ? order.reduce<Array.NonEmptyReadonlyArray<Justification>>((line, rank) => {
                      const before = lineWidth(line);
                      const slack = width - before;
                      const stretching = slack >= 0;
                      const sign = stretching ? 1 : -1;
                      const group = line.flatMap((state, index) => levers(state, stretching, rank).map((lever) => ({ ...lever, index }))).filter((lever) => lever.capacity > 0);
                      const total = Math.sumPrecise(group.map(Struct.get('capacity')));
                      const target = Math.min(Math.abs(slack), total);
                      const [continuous, discrete] = Array.partition(group, (lever) => (lever.continuous ? Result.succeed(lever) : Result.fail(lever)));
                      const placed = discrete.reduce((current, { index, capacity, take }) => {
                          const amount = (target * capacity) / total;
                          const prior = Array.getUnsafe(current, index);
                          const next = take(prior, amount);
                          const [priorWidth, nextWidth] = [widthOf(prior), widthOf(next)];
                          const gain = sign * (nextWidth - priorWidth);
                          return gain > 0 && gain <= amount + globalThis.Number.EPSILON * (Math.abs(priorWidth) + Math.abs(nextWidth)) ? Array.map(current, (state, at) => (at === index ? next : state)) : current;
                      }, line);
                      const rest = Math.max(0, target - Math.abs(lineWidth(placed) - before));
                      const shared = Math.sumPrecise(continuous.map(Struct.get('capacity')));
                      return continuous.reduce((current, { index, capacity, take }) => Array.map(current, (state, at) => (at === index ? take(state, Math.min(capacity, (rest * capacity) / shared)) : state)), placed);
                  }, unjustified)
                : unjustified;
        const finished = Array.map(fitted, (state) => state.finish());
        return {
            runs: Array.map(finished, Struct.pick(['shaped', 'face', 'font', 'ratios'])),
            addedWidths: Record.map(Struct.Record(Mechanism.literals, 0), (_, mechanism) => Math.sumPrecise(finished.map(({ added }) => added[mechanism]))),
        };
    };

    reshape({ run = this.run, words = this.words, scales = this.scales, font = this.font }: Partial<Pick<Justification, 'run' | 'words' | 'scales' | 'font'>>): Justification {
        const raw = ShapedText.of(font, run, this.style);
        const shaped = scales.size === 0 ? raw : ShapedText.make({ ...raw, glyphs: raw.glyphs.map((glyph) => Option.match(Option.fromUndefinedOr(scales.get(glyph.cluster)), { onNone: () => glyph, onSome: (scale) => ({ ...rescaled(glyph, scale), xAdvance: glyph.xAdvance * scale }) })) });
        return new Justification({ ...this, run, words, scales, font, shaped, base: bases({ ...this, run, words, font }, shaped) });
    }
    applyFeature(feature: Feature, limit: number) {
        const next = this.reshape({ run: { ...this.run, features: [...this.run.features, feature] } });
        const [before, after] = [widthOf(this), widthOf(next)];
        const lineGain = after - before;
        return Option.liftPredicate({ next, gain: next.shaped.advance() - this.shaped.advance(), lineGain }, () => lineGain * Math.sign(limit) > 0 && Math.abs(lineGain) <= Math.abs(limit) + globalThis.Number.EPSILON * (Math.abs(before) + Math.abs(after)));
    }
    adjustSpacing(axis: Spacing, amount: number) {
        return new Justification({ ...this, amounts: { ...this.amounts, [axis]: this.amounts[axis] + amount } });
    }
    gain(mechanism: Mechanism, width: number) {
        return new Justification({ ...this, added: { ...this.added, [mechanism]: this.added[mechanism] + width } });
    }
    widen(target: number): Justification {
        const tolerance = this.font.em(1) * this.style.size;
        return Array.findFirst(this.face.axes, ({ tag }) => tag === Variations.registered.width).pipe(
            Option.filter(() => Math.abs(target - this.base.glyph) > tolerance),
            Option.match({
                onNone: () => this,
                onSome: ({ min, max, value, default: origin }) => {
                    const sign = Math.sign(target - this.base.glyph);
                    const at = (coordinate: number): Probe => ({ coordinate, state: this.reshape({ font: Variations.font(this.face, CharacterStyle.make({ ...this.style, variations: { ...this.style.variations, [Variations.registered.width]: coordinate } }), this.synthesis) }) });
                    const search = (near: Probe, far: Probe): Justification => {
                        const middle = at((near.coordinate + far.coordinate) / 2);
                        const miss = middle.state.base.glyph - target;
                        return Math.abs(miss) <= tolerance || Math.abs(far.coordinate - near.coordinate) <= (middle.coordinate < origin ? origin - min : max - origin) / F2DOT14
                            ? Array.min(
                                  [near, middle, far],
                                  Order.mapInput(Order.Number, (probe: Probe) => Math.abs(probe.state.base.glyph - target)),
                              ).state
                            : search(...(sign * miss < 0 ? ([middle, far] as const) : ([near, middle] as const)));
                    };
                    const bound = at(sign > 0 ? max : min);
                    const current = Record.get(Variations.resolve(this.face, this.style), Variations.registered.width).pipe(Option.getOrElse(() => value));
                    return sign * (bound.state.base.glyph - target) > 0 ? search({ coordinate: current, state: this }, bound) : bound.state;
                },
            }),
        );
    }
    finish() {
        const { spacing } = this.paragraph;
        const measured = widths(this);
        const { base, shaped, font } = this.widen(measured.glyph);
        const scale = divideOr(measured.glyph, base.glyph, 1);
        const wordRatio = divideOr(measured.word, base.word, spacing.word.desired);
        const slot = divideOr(measured.letter, base.slots.size, 0);
        const [, glyphs] = Array.mapAccum(shaped.glyphs, { cluster: 0, addedAdvance: 0 }, (previous, each, at) => {
            const scaled = rescaled(each, scale);
            const letter = isLetter(shaped.text, each);
            const ratio = letter ? scale : 1;
            const xAdvance = each.xAdvance * (!letter && isWordSpace(shaped.text, each.cluster) ? wordRatio : ratio) + (base.slots.has(at) ? slot : 0);
            return each.xAdvance === 0 || each.class === 'MARK'
                ? ([previous, { ...scaled, xOffset: scaled.xOffset - (each.cluster >= previous.cluster ? previous.addedAdvance : 0) }] as const)
                : ([
                      { cluster: each.cluster, addedAdvance: xAdvance - each.xAdvance * scale },
                      { ...scaled, xAdvance },
                  ] as const);
        });
        return {
            shaped: ShapedText.make({ ...shaped, glyphs }),
            face: this.face,
            font: font.font,
            ratios: { word: divideOr(measured.word, this.base.word, spacing.word.desired), letter: divideOr(slot, base.space, spacing.letter.desired), glyph: divideOr(measured.glyph, this.base.glyph, spacing.glyph.desired) },
            added: { ...this.added, word: measured.word - this.base.word, letter: measured.letter, glyph: measured.glyph - this.base.glyph },
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternate = (style: CharacterStyle) => Option.filter(Record.get(style.features, Layout.justificationAlternates), Number.isGreaterThan(0));
const rescaled = (glyph: ShapedText['glyphs'][number], ratio: number): ShapedText['glyphs'][number] => ({ ...glyph, xOffset: glyph.xOffset * ratio, scale: glyph.scale * ratio, extents: Option.map(glyph.extents, (box) => ({ ...box, xBearing: box.xBearing * ratio, width: box.width * ratio })) });
const isWordSpace = (text: string, cluster: number) => SEPARATORS.has(text.codePointAt(cluster) ?? 0);
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && !SPACE_SEPARATOR.test(String.fromCodePoint(text.codePointAt(cluster) ?? 0));
const divideOr = (value: number, divisor: number, fallback: number) => Option.getOrElse(Number.divide(value, divisor), () => fallback);
const bases = ({ face, font, style, script, words, run, paragraph }: Pick<Justification, 'face' | 'font' | 'style' | 'script' | 'words' | 'run' | 'paragraph'>, shaped: ShapedText) => {
    const { text } = shaped;
    const joined = [...words.numbers(Span.of(text)), ...Kashida.joins(words).map(Struct.get('join'))];
    const spans = Option.match(run.item, { onNone: () => joined, onSome: (slice) => joined.filter((span) => span.overlaps(slice)) }).toSorted(BY_SPAN_START);
    const placed = Array.filterMap(shaped.glyphs, (each, at) => (isLetter(text, each) ? Result.succeed({ at, cluster: each.cluster, xAdvance: each.xAdvance }) : Result.failVoid));
    const pairs = Array.match(CATEGORIES[script.spacing].spaces(paragraph).letter, { onEmpty: Array.empty, onNonEmpty: () => Array.window(placed, 2) });
    const ordered = spans.length === 0 ? pairs : pairs.toSorted((left, right) => Math.min(left[0].cluster, left[1].cluster) - Math.min(right[0].cluster, right[1].cluster));
    const [, slotIndices] = Array.mapAccum(ordered, 0, (cursor, [before, after]) => {
        const at = Option.match(
            Array.findFirstIndex(spans.slice(cursor), ({ end }) => end > Math.min(before.cluster, after.cluster)),
            { onNone: () => spans.length, onSome: (offset) => cursor + offset },
        );
        const span = spans[at];
        return [at, span !== undefined && span.contains(before.cluster) && span.contains(after.cluster) ? Option.none<number>() : Option.some(before.at)] as const;
    });
    return {
        word: Math.sumPrecise(shaped.glyphs.filter(({ cluster }) => isWordSpace(text, cluster)).map(Struct.get('xAdvance'))),
        slots: new Set(Array.getSomes(slotIndices)),
        space: face.glyph(0x20).pipe(
            Option.map((glyph) => font.em(font.font.glyphHAdvance(glyph)) * style.size),
            Option.getOrElse(Function.constant(0)),
        ),
        glyph: Math.sumPrecise(placed.map(Struct.get('xAdvance'))),
    };
};
const widths = ({ base, paragraph: { spacing }, amounts }: Justification) => Record.map(EXTENTS, (extent, axis) => extent(base) * spacing[axis].desired + amounts[axis]);
const widthOf = (state: Justification) => {
    const { word, letter, glyph } = widths(state);
    return state.shaped.advance() + word - state.base.word + letter + glyph - state.base.glyph;
};
const lineWidth = (line: Array.NonEmptyReadonlyArray<Justification>) => Math.sumPrecise(line.map(widthOf));
const ranks = (state: Justification): Record.ReadonlyRecord<Mechanism, readonly number[]> => {
    const { priority, ligatures } = state.paragraph;
    const category = CATEGORIES[state.script.spacing];
    return {
        ...category.spaces(state.paragraph),
        glyph: [priority.glyph],
        alternates: alternate(state.style).pipe(Option.as(priority.alternates), Option.toArray),
        ligatures: Array.match(ligatures, { onEmpty: Array.empty, onNonEmpty: () => [priority.ligatures] }),
        kashida: category.kashida(state.paragraph),
    };
};
const spaced =
    (axis: Spacing) =>
    (state: Justification, stretching: boolean): readonly Lever[] => {
        const range = state.paragraph.spacing[axis];
        return [{ mechanism: axis, capacity: EXTENTS[axis](state.base) * (stretching ? range.max - range.desired : range.desired - range.min), continuous: true, take: (current, amount) => current.adjustSpacing(axis, stretching ? amount : -amount) }];
    };
const LEVERS = {
    word: spaced('word'),
    letter: spaced('letter'),
    glyph: spaced('glyph'),
    alternates: (state, stretching) =>
        alternate(state.style).pipe(
            Option.filter(() => stretching),
            Option.match({
                onNone: Array.empty,
                onSome: (value) => {
                    const feature = new Feature(Layout.justificationAlternates, value);
                    return [
                        {
                            mechanism: 'alternates',
                            capacity: Option.match(state.applyFeature(feature, globalThis.Number.POSITIVE_INFINITY), { onNone: Function.constant(0), onSome: Struct.get('lineGain') }),
                            continuous: false,
                            take: (current, amount) => Option.match(current.applyFeature(feature, amount), { onNone: () => current, onSome: ({ next, gain }) => next.gain('alternates', gain) }),
                        },
                    ];
                },
            }),
        ),
    ligatures: (state, stretching) => {
        const sign = stretching ? 1 : -1;
        const { font, style, run, words, paragraph } = state;
        const advance = (word: Span, features: typeof run.features) => ShapedText.of(font, { ...run, item: Option.some(word), features }, style).advance();
        const toggles = words
            .within(spanOf(run))
            .flatMap(({ span }) => {
                const plain = advance(span, run.features);
                return Array.cartesian(paragraph.ligatures, TOGGLES).map(([tag, value]) => {
                    const feature = new Feature(tag, value, span.start, span.end);
                    return { feature, gain: sign * (advance(span, [...run.features, feature]) - plain) };
                });
            })
            .filter(({ gain }) => gain > 0)
            .toSorted(BY_GAIN);
        return Array.match(toggles, {
            onEmpty: Array.empty,
            onNonEmpty: (held) => [
                {
                    mechanism: 'ligatures',
                    capacity: Math.sumPrecise(held.map(Struct.get('gain'))),
                    continuous: false,
                    take: (current, amount) => held.reduce((applied, { feature }) => Option.match(applied.applyFeature(feature, sign * (amount - Math.abs(widthOf(applied) - widthOf(current)))), { onNone: () => applied, onSome: ({ next, gain }) => next.gain('ligatures', gain) }), current),
                },
            ],
        });
    },
    kashida: (state, stretching, rank) => (stretching ? Kashida.mechanisms(state, rank) : []),
} as const satisfies Record<Mechanism, (state: Justification, stretching: boolean, rank: number) => readonly Lever[]>;
const levers = (state: Justification, stretching: boolean, rank: number) =>
    state
        .pipe(
            ranks,
            Record.collect((mechanism, held) => (held.includes(rank) ? LEVERS[mechanism](state, stretching, rank) : [])),
        )
        .flat();
const spanOf = (run: Item['run']) => Option.getOrElse(run.item, () => Span.of(run.text));
const extent = (items: Array.NonEmptyReadonlyArray<Item>) => Span.make({ start: spanOf(Array.headNonEmpty(items).run).start, end: spanOf(Array.lastNonEmpty(items).run).end });
const prepare = (item: Item, paragraph: ParagraphStyle, { within, reach }: { readonly within: Span; readonly reach: number }): Justification => {
    const { face, font, style } = item;
    const { text } = item.run;
    const span = spanOf(item.run);
    const window = Span.make({ start: Math.max(within.start, span.start - 1), end: Math.min(reach, span.end + String.fromCodePoint(text.codePointAt(span.end) ?? 0).length) });
    const held = (tag: string) => face.layout.features.some((feature) => feature.tag === tag);
    const trims = held('halt') && !WIDTHS.some((tag) => Option.exists(Record.get(style.features, tag), Number.isGreaterThan(0)));
    const contextual = trims && held('chws');
    const glyphs = new Map(trims ? ShapedText.of(font, { ...item.run, item: Option.some(window), kerns: [] }, style).glyphs.map(({ cluster, glyph }) => [cluster, glyph] as const) : []);
    const units = Span.graphemes(text, window).map((unit) => ({
        unit,
        kind: CharacterClass.of(
            text.codePointAt(unit.start) ?? 0,
            Option.fromUndefinedOr(glyphs.get(unit.start)).pipe(
                Option.flatMap((glyph) => Option.fromUndefinedOr(font.font.glyphExtents(glyph)).pipe(Option.map(({ xBearing, width }) => ({ advance: font.font.glyphHAdvance(glyph), left: xBearing, right: xBearing + width })))),
                Option.getOrUndefined,
            ),
        ),
    }));
    const trimmed = units.flatMap(({ unit, kind }, at) =>
        Option.fromUndefinedOr(COLLAPSE[kind]).pipe(
            Option.flatMap(({ beside, after }) => Option.filter(Array.get(units, at + beside), (next) => trims && span.contains(unit.start) && within.contains(next.unit.start) && after.has(next.kind))),
            Option.filter((next) => !contextual || !span.contains(next.unit.start)),
            Option.match({ onNone: Array.empty, onSome: () => [new Feature('halt', 1, unit.start, unit.end)] }),
        ),
    );
    const autospaced = Array.window(units, 2)
        .filter(([own, next]) => span.contains(own.unit.start) && Option.exists(Option.fromUndefinedOr(AUTOSPACE[own.kind]), (followers) => followers.has(next.kind)))
        .map(([, next]) => ({ index: next.unit.start, length: 1, kerning: face.aspect('ic-width') * 0.125, stated: 0, baselineShift: 0 }));
    const run = {
        ...item.run,
        features: [...alternate(style).pipe(Option.as(new Feature(Layout.justificationAlternates, 0)), Option.toArray), ...item.run.features, ...(contextual ? [new Feature('chws', 1, span.start, span.end)] : []), ...trimmed],
        kerns: [...autospaced, ...item.run.kerns],
    };
    const shaped = ShapedText.of(font, run, style);
    return CATEGORIES[item.script.spacing].prepare(new Justification({ ...item, paragraph, run, shaped, base: bases({ ...item, paragraph, run }, shaped), scales: new Map(), added: Struct.Record(Mechanism.literals, 0), amounts: Struct.Record(Struct.keys(EXTENTS), 0) }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Justification };
