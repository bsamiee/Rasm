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
import { Direction } from '#/text/direction';
import { Joining } from '#/text/joining';
import type { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import type { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Mechanism = typeof Mechanism.Type;
type Class = typeof CharacterClass.Type;
type Spacing = keyof ParagraphStyle['spacing'];
type Positions = Extract<CharacterStyle['spacingTrim'], { readonly _tag: 'Positions' }>;
type Context = Extract<CharacterStyle['autospace']['spacing'], { readonly _tag: 'Spaced' }>['contexts'][number];
type Item = {
    readonly face: Face;
    readonly font: ReturnType<typeof Variations.font>;
    readonly synthesis: typeof Face.Synthesis.Type;
    readonly run: typeof ShapedText.Run.Type;
    readonly style: CharacterStyle;
    readonly script: ScriptRun;
    readonly words: Words;
};
type Unit = { readonly span: Span; readonly codePoint: number; readonly kind: Class; readonly size: number };
type Lever = { readonly mechanism: Mechanism; readonly capacity: number; readonly continuous: boolean; readonly take: (state: Justification, amount: number) => Justification };
type Probe = { readonly coordinate: number; readonly state: Justification };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPACE_SEPARATOR = /^\p{Zs}$/u;
const SPACE = /^\p{Z}$/u;
const CLUSTERS = new WeakMap<Words, { readonly spans: readonly Span[]; readonly owners: readonly number[] }>();
const TOGGLES = [0, 1] as const;
const F2DOT14 = 2 ** 14;
const WIDTHS = new Set(['halt', 'hwid', 'palt', 'pwid', 'qwid', 'twid', 'valt', 'vhal', 'vpal']);
const HALVED = new Set<Class>(['opening', 'closing', 'middle-dot']);
const COLLAPSE: Partial<Record<Class, { readonly offset: number; readonly beside: Partial<Record<Class, (neighbor: number, own: number) => boolean>> }>> = {
    opening: { offset: -1, beside: { opening: Function.constTrue, 'middle-dot': Function.constTrue, 'ideographic-space': Function.constTrue, 'narrow-opening': Function.constTrue, closing: Number.isGreaterThanOrEqualTo } },
    closing: { offset: 1, beside: { closing: Function.constTrue, 'middle-dot': Function.constTrue, 'ideographic-space': Function.constTrue, 'narrow-closing': Function.constTrue, opening: Number.isGreaterThan } },
};
const TRIMS = {
    start: { 'trim-start': Function.constTrue, 'space-start': Function.constFalse, 'space-first': (first: boolean) => !first },
    adjacent: { 'trim-adjacent': true, 'space-adjacent': false },
    end: { 'trim-end': { trimmed: true, released: false }, 'allow-end': { trimmed: false, released: true }, 'space-end': { trimmed: false, released: false } },
} as const satisfies { readonly [Position in Exclude<keyof Positions, '_tag'>]: Record<Positions[Position], unknown> };
const SPACING_TRIM = CharacterStyle.fields.spacingTrim.schema;
const FRENCH: Record<'before' | 'after', ReadonlyMap<number, readonly number[]>> = {
    before: new Map([
        [0x21, [0x20_2f, 0x20_09]],
        [0x3a, [0xa0, 0x20]],
        [0x3b, [0x20_2f, 0x20_09]],
        [0x3f, [0x20_2f, 0x20_09]],
        [0xbb, [0xa0, 0x20]],
    ]),
    after: new Map([[0xab, [0xa0, 0x20]]]),
};
const EXISTING = { insert: [], replace: [0x20] } as const satisfies Record<Extract<CharacterStyle['autospace']['spacing'], { readonly _tag: 'Spaced' }>['existing'], readonly number[]>;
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
        readonly lead: number;
        readonly added: Record.ReadonlyRecord<Mechanism, number>;
        readonly amounts: Record.ReadonlyRecord<Spacing, number>;
    }
> {
    static readonly Mechanism = Mechanism;
    static readonly measure = (item: Item, paragraph: ParagraphStyle) => {
        const plan = spacing(item, { line: [item], bounds: Span.of(item.run.text) });
        const { start, end } = trimming(item.style);
        const open = prepare(item, paragraph, { plan, start: false, end: false, trailing: true });
        const width = widthOf(open);
        const closed = (trimmed: boolean) => (Array.isReadonlyArrayEmpty(plan.trailing) && !(trimmed && Array.isReadonlyArrayNonEmpty(plan.end)) ? width : widthOf(prepare(item, paragraph, { plan, start: false, end: trimmed, trailing: false })));
        const ended = closed(end.trimmed);
        const opened = Array.isReadonlyArrayNonEmpty(plan.start) && (start(true) || start(false)) ? width - widthOf(prepare(item, paragraph, { plan, start: true, end: false, trailing: true })) : 0;
        const held = Array.dedupe(open.pipe(ranks, Record.values).flat());
        const pulled = Record.map({ stretch: true, shrink: false }, (stretching) => held.flatMap((rank) => levers(open, stretching, rank)));
        return {
            width,
            capacity: Record.map(Struct.Record(Mechanism.literals, 0), (_, mechanism) => Record.map(pulled, (direction) => Math.sumPrecise(direction.filter((lever) => lever.mechanism === mechanism).map(Struct.get('capacity'))))),
            edges: { start: (first: boolean) => (start(first) ? opened : 0), end: { removed: width - ended, released: end.released ? ended - closed(true) : 0 } },
        };
    };
    static readonly justify = (items: Array.NonEmptyReadonlyArray<Item>, paragraph: ParagraphStyle, { width, justified, start, end }: { readonly width: number; readonly justified: boolean; readonly start: Option.Option<boolean>; readonly end: boolean }) => {
        const bounds = extent(items);
        const last = items.length - 1;
        const lineup = Array.map(items, (item, at) => {
            const trims = trimming(item.style);
            const plan = spacing(item, { line: items, bounds });
            return { trims, set: (closes: boolean) => prepare(item, paragraph, { plan, start: at === 0 && Option.exists(start, trims.start), end: at === last && end && closes, trailing: true }) };
        });
        const natural = Array.map(lineup, ({ trims, set }) => set(trims.end.trimmed));
        const closing = Array.lastNonEmpty(lineup);
        const unjustified = end && closing.trims.end.released && width < lineWidth(natural) ? Array.append(Array.initNonEmpty(natural), closing.set(true)) : natural;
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
        const shaped = shapedOf({ ...this, run, scales, font });
        return new Justification({ ...this, run, words, scales, font, shaped, base: bases({ ...this, words, font }, shaped) });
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
const rescaled = (glyph: ShapedText['glyphs'][number], ratio: number): ShapedText['glyphs'][number] => ({ ...glyph, xOffset: glyph.xOffset * ratio, scale: { ...glyph.scale, x: glyph.scale.x * ratio }, extents: Option.map(glyph.extents, (box) => ({ ...box, xBearing: box.xBearing * ratio, width: box.width * ratio })) });
const isWordSpace = (text: string, cluster: number) => CharacterStyle.separators.has(text.codePointAt(cluster) ?? 0);
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && !SPACE_SEPARATOR.test(String.fromCodePoint(text.codePointAt(cluster) ?? 0));
const divideOr = (value: number, divisor: number, fallback: number) => Option.getOrElse(Number.divide(value, divisor), () => fallback);
const shapedOf = ({ font, run, style, scales, lead }: Pick<Justification, 'font' | 'run' | 'style' | 'scales' | 'lead'>) => {
    const raw = ShapedText.of(font, run, style);
    return ShapedText.make({
        ...raw,
        glyphs: raw.glyphs.map((glyph, at) => {
            const scaled = Option.match(Option.fromUndefinedOr(scales.get(glyph.cluster)), { onNone: () => glyph, onSome: (scale) => ({ ...rescaled(glyph, scale), xAdvance: glyph.xAdvance * scale }) });
            return at === 0 ? { ...scaled, xAdvance: scaled.xAdvance + lead, xOffset: scaled.xOffset + lead } : scaled;
        }),
    });
};
const bases = ({ face, font, style, script, words, paragraph }: Pick<Justification, 'face' | 'font' | 'style' | 'script' | 'words' | 'paragraph'>, shaped: ShapedText) => {
    const { text, span } = shaped;
    const placed = Array.filterMap(shaped.glyphs, (each, at) => (isLetter(text, each) ? Result.succeed({ at, cluster: each.cluster, xAdvance: each.xAdvance }) : Result.failVoid));
    const slots = Array.match(CATEGORIES[script.spacing].spaces(paragraph).letter, {
        onEmpty: Array.empty,
        onNonEmpty: () => {
            const unbroken = [...words.numbers(span), ...words.within(span).flatMap((word) => Joining.joins(text, word.span))];
            return Array.window(placed, 2)
                .filter(([before, after]) => !unbroken.some((held) => held.contains(before.cluster) && held.contains(after.cluster)))
                .map(([before]) => before.at);
        },
    });
    return {
        word: Math.sumPrecise(shaped.glyphs.filter(({ cluster }) => isWordSpace(text, cluster)).map(Struct.get('xAdvance'))),
        slots: new Set(slots),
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
const positioned = ({ start, adjacent, end }: Positions) => ({ all: false, start: TRIMS.start[start], adjacent: TRIMS.adjacent[adjacent], end: TRIMS.end[end] });
const trimming = (style: CharacterStyle) =>
    SPACING_TRIM.match(style.spacingTrim, {
        Positions: positioned,
        TrimAll: () => ({ ...positioned(SPACING_TRIM.cases.Positions.make({ start: 'space-start', adjacent: 'space-adjacent', end: 'space-end' })), all: true }),
        Auto: () => positioned(SPACING_TRIM.cases.Positions.make({ start: 'space-first', end: 'trim-end' })),
    });
const halt = (unit: Unit) => [new Feature('halt', 1, unit.span.start, unit.span.end)];
const row = (index: number, kerning: number) => ({ index, length: 1, kerning, stated: 0, baselineShift: 0 });
const classed =
    (kind: Class) =>
    ({ face, style }: Item, before: Unit, after: Unit) =>
        Option.liftPredicate(style.autospace.size * face.aspect('ic-width'), () => Array.contains([before.kind, after.kind], 'ideograph') && Array.contains([before.kind, after.kind], kind));
const CONTEXTS = {
    'ideograph-alpha': classed('letter'),
    'ideograph-numeric': classed('numeral'),
    punctuation: ({ face, font, style }, before, after) =>
        Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(FRENCH.before.get(after.codePoint)), () => !SPACE.test(String.fromCodePoint(before.codePoint))), Option.filter(Option.fromUndefinedOr(FRENCH.after.get(before.codePoint)), () => !SPACE.test(String.fromCodePoint(after.codePoint)))]).pipe(
            Option.filter(() => Option.exists(style.language, (tag) => new Intl.Locale(tag).language === 'fr')),
            Option.flatMap((spaces) => Array.findFirst(spaces, (codePoint) => face.glyph(codePoint))),
            Option.map((glyph) => font.em(font.font.glyphHAdvance(glyph))),
        ),
} as const satisfies Record<Context, (item: Item, before: Unit, after: Unit) => Option.Option<number>>;
const spacing = (item: Item, { line, bounds }: { readonly line: Array.NonEmptyReadonlyArray<Item>; readonly bounds: Span }) => {
    const { face, font, style, run, words } = item;
    const { text } = run;
    const span = spanOf(run);
    const within = extent(line);
    const trims = trimming(style);
    const { contexts, replaced } = CharacterStyle.fields.autospace.schema.fields.spacing.schema.match(style.autospace.spacing, {
        None: () => ({ contexts: Array.empty<Context>(), replaced: EXISTING.insert }),
        Spaced: (setting) => ({ contexts: setting.contexts, replaced: EXISTING[setting.existing] }),
        Auto: () => ({ contexts: Struct.keys(CONTEXTS), replaced: EXISTING.insert }),
    });
    const held = (tag: string) => face.layout.features.some((feature) => feature.tag === tag);
    const halving = held('halt') && Record.every(style.resolveFeatures(false), (value, tag) => value === 0 || !WIDTHS.has(tag));
    const contextual = halving && trims.adjacent && !trims.all && held('chws');
    const { spans, owners } = CLUSTERS.getOrInsertComputed(words, () => {
        const clusters = Span.graphemes(words.text);
        return { spans: clusters, owners: clusters.flatMap((cluster, index) => Array.makeBy(cluster.length, Function.constant(index))) };
    });
    const near = (offset: number) =>
        Option.flatMap(
            Option.liftPredicate(offset, (at) => bounds.contains(at)),
            (at) => Array.get(spans, owners[at] ?? -1),
        );
    const before = Option.filter(near(span.start - 1), (previous) => previous.end <= span.start);
    const first = near(span.end);
    const second = Option.flatMap(first, (next) => (Array.contains(replaced, text.codePointAt(next.start) ?? 0) ? near(next.end) : Option.none()));
    const clusters = [...Option.toArray(before), ...Span.graphemes(text, span), ...Option.toArray(first), ...Option.toArray(second)];
    const window = Span.make({ start: Array.headNonEmpty(Array.append(clusters, span)).start, end: Array.lastNonEmpty(Array.prepend(clusters, span)).end });
    const glyphs = new Map(halving ? ShapedText.of(font, { ...run, item: Option.some(window), kerns: [] }, style).glyphs.map(({ cluster, glyph }) => [cluster, glyph] as const) : []);
    const owner = (offset: number) => Array.findFirst(line, (each) => spanOf(each.run).contains(offset)).pipe(Option.getOrElse(() => item));
    const reversed = (unit: Unit) => Option.exists(owner(unit.span.start).run.direction, (direction) => Direction.level(direction) === 1);
    const units = clusters.map((cluster): Unit => {
        const own = owner(cluster.start);
        const codePoint = text.codePointAt(cluster.start) ?? 0;
        const ink = Option.fromUndefinedOr(own === item ? glyphs.get(cluster.start) : undefined).pipe(
            Option.orElse(() => Option.filter(own.face.glyph(codePoint), () => halving)),
            Option.flatMap((glyph) => Option.map(Option.fromUndefinedOr(own.font.font.glyphExtents(glyph)), ({ xBearing, width }) => ({ advance: own.font.font.glyphHAdvance(glyph), left: xBearing, right: xBearing + width }))),
        );
        return { span: cluster, codePoint, kind: CharacterClass.of(cluster.slice(text), { language: own.style.language, ink }), size: own.style.size };
    });
    const inner = units.filter((own) => span.contains(own.span.start));
    const gap = (left: Unit, right: Unit) => Option.firstSomeOf(contexts.map((context) => CONTEXTS[context](item, left, right)));
    const rows = [
        ...Array.window(units, 2).flatMap(([left, right]) =>
            span.contains(left.span.start) && !(reversed(left) && !reversed(right))
                ? gap(left, right).pipe(
                      Option.map((width) => row(right.span.start, width)),
                      Option.toArray,
                  )
                : [],
        ),
        ...Array.window(units, 3).flatMap(([left, middle, right]) =>
            Array.contains(replaced, middle.codePoint)
                ? Option.toArray(gap(left, right)).flatMap((width) => [
                      ...(span.contains(left.span.start) ? [row(middle.span.start, width)] : []),
                      ...(span.contains(middle.span.start)
                          ? face.advance(middle.codePoint).pipe(
                                Option.map((advance) => row(middle.span.end, -advance)),
                                Option.toArray,
                            )
                          : []),
                  ])
                : [],
        ),
    ];
    return {
        features: [
            ...(contextual ? [new Feature('chws', 1, span.start, span.end)] : []),
            ...units
                .filter(
                    (own, at) =>
                        halving &&
                        span.contains(own.span.start) &&
                        (trims.all
                            ? HALVED.has(own.kind)
                            : trims.adjacent &&
                              Option.gen(function* () {
                                  const { offset, beside } = yield* Option.fromUndefinedOr(COLLAPSE[own.kind]);
                                  const neighbor = yield* Option.filter(Array.get(units, at + offset), (next) => within.contains(next.span.start) && !(contextual && span.contains(next.span.start)));
                                  const collapses = yield* Option.fromUndefinedOr(beside[neighbor.kind]);
                                  return collapses(neighbor.size, own.size);
                              }).pipe(Option.getOrElse(Function.constFalse))),
                )
                .flatMap(halt),
        ],
        kerns: rows.filter(({ index }) => index < span.end),
        trailing: rows.filter(({ index }) => index >= span.end),
        lead: Option.flatMap(Option.all([Option.flatMap(before, () => Array.head(units)), Array.head(inner)]), ([left, right]) => (reversed(left) && !reversed(right) ? gap(left, right) : Option.none())).pipe(Option.getOrElse(() => 0)),
        start: Array.head(inner).pipe(
            Option.filter((own) => halving && own.kind === 'opening'),
            Option.match({ onNone: Array.empty, onSome: halt }),
        ),
        end: Array.last(inner).pipe(
            Option.filter((own) => halving && own.kind === 'closing'),
            Option.match({ onNone: Array.empty, onSome: halt }),
        ),
    };
};
const prepare = (item: Item, paragraph: ParagraphStyle, { plan, ...edges }: { readonly plan: ReturnType<typeof spacing>; readonly start: boolean; readonly end: boolean; readonly trailing: boolean }): Justification => {
    const run = {
        ...item.run,
        features: [...alternate(item.style).pipe(Option.as(new Feature(Layout.justificationAlternates, 0)), Option.toArray), ...item.run.features, ...plan.features, ...(edges.start ? plan.start : []), ...(edges.end ? plan.end : [])],
        kerns: [...plan.kerns, ...(edges.trailing ? plan.trailing : []), ...item.run.kerns],
    };
    const placed = { ...item, run, scales: new Map<number, number>(), lead: plan.lead * item.style.size };
    const shaped = shapedOf(placed);
    return CATEGORIES[item.script.spacing].prepare(new Justification({ ...placed, paragraph, shaped, base: bases({ ...item, paragraph }, shaped), added: Struct.Record(Mechanism.literals, 0), amounts: Struct.Record(Struct.keys(EXTENTS), 0) }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Justification };
