import { Array, Data, Filter, Function, Number, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Feature } from 'harfbuzzjs';
import { GeneralCategory, GeneralCategoryGroup } from 'icu';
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
type Positions = Extract<CharacterStyle['spacingTrim'], { readonly _tag: 'Positions' }>;
type Spaced = Extract<CharacterStyle['autospace']['spacing'], { readonly _tag: 'Spaced' }>;
type Item = {
    readonly face: Face;
    readonly font: ReturnType<typeof Variations.font>;
    readonly synthesis: typeof Face.Synthesis.Type;
    readonly run: typeof ShapedText.Run.Type;
    readonly style: CharacterStyle;
    readonly script: ScriptRun;
    readonly words: Words;
};
type Unit = { readonly span: Span; readonly codePoint: number; readonly kind: Class; readonly size: number; readonly level: number };
type Lever = { readonly mechanism: Mechanism; readonly capacity: number; readonly take: (state: Justification, amount: number) => Justification };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEPARATORS = GeneralCategoryGroup.separator();
const CLUSTERS = Function.memoize((words: Words) => new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(words.text));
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
const EXISTING = { insert: [], replace: [0x20] } as const satisfies Record<Spaced['existing'], readonly number[]>;
const EXTENTS = {
    word: (base) => base.word,
    letter: (base) => base.slots.size * base.space,
    glyph: (base) => base.glyph,
} as const satisfies Record<keyof ParagraphStyle['spacing'], (base: Justification['base']) => number>;
const CATEGORIES: Record<ScriptRun['spacing'], { readonly spaces: (paragraph: ParagraphStyle) => Record<'word' | 'letter', readonly number[]>; readonly kashida?: typeof Kashida }> = {
    block: { spaces: ({ priority: { word, letter } }) => ({ word: [Math.max(word, letter)], letter: [Math.min(word, letter)] }) },
    clustered: { spaces: ({ priority: { word, letter } }) => ({ word: [Math.min(word, letter)], letter: [Math.max(word, letter)] }) },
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
        kashida: Kashida,
    },
    other: { spaces: ({ priority: { word, letter } }) => ({ word: [word], letter: [letter] }) },
};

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
    }
> {
    static readonly Mechanism = Mechanism;
    static readonly measure = (item: Item, paragraph: ParagraphStyle) => {
        const plan = spacing(item, { line: [item], bounds: Span.of(item.run.text) });
        const open = prepare(item, paragraph, plan);
        const width = widthOf(open);
        const closed = (ending: readonly Feature[]) => (plan.enclosed.length === plan.kerns.length && Array.isReadonlyArrayEmpty(ending) ? width : widthOf(prepare(item, paragraph, { ...plan, features: [...plan.features, ...ending], kerns: plan.enclosed })));
        const ended = closed(plan.end.trimmed);
        return {
            width,
            capacity: open.pipe(
                ranks,
                Record.map((held, mechanism) => Record.map({ stretch: 1, shrink: -1 }, (sign) => Math.sumPrecise(held.flatMap((rank) => LEVERS[mechanism](open, sign, rank)).map(Struct.get('capacity'))))),
            ),
            edges: {
                start: (first: boolean) => Array.match(plan.start(first), { onEmpty: () => 0, onNonEmpty: (opening) => width - widthOf(prepare(item, paragraph, { ...plan, features: [...plan.features, ...opening] })) }),
                end: { removed: width - ended, released: Array.match(plan.end.released, { onEmpty: () => 0, onNonEmpty: (ending) => ended - closed(ending) }) },
            },
        };
    };
    static readonly justify = (items: Array.NonEmptyReadonlyArray<Item>, paragraph: ParagraphStyle, { width, justified, start, end }: { readonly width: number; readonly justified: boolean; readonly start: Option.Option<boolean>; readonly end: boolean }) => {
        const bounds = extent(items);
        const last = items.length - 1;
        const lineup = Array.map(items, (item, at) => {
            const plan = spacing(item, { line: items, bounds });
            const opening = at === 0 ? Option.toArray(start).flatMap(plan.start) : [];
            return { ends: Record.map(plan.end, (ending) => (at === last && end ? ending : [])), set: (ending: readonly Feature[]) => prepare(item, paragraph, { ...plan, features: [...plan.features, ...opening, ...ending] }) };
        });
        const natural = Array.map(lineup, ({ ends, set }) => set(ends.trimmed));
        const { ends, set } = Array.lastNonEmpty(lineup);
        const unjustified = Array.isReadonlyArrayNonEmpty(ends.released) && width < lineWidth(natural) ? Array.append(Array.initNonEmpty(natural), set(ends.released)) : natural;
        const order = Array.dedupeAdjacent(unjustified.flatMap((state) => state.pipe(ranks, Record.values).flat()).toSorted(Order.Number));
        const fitted =
            justified || width < lineWidth(unjustified)
                ? order.reduce<Array.NonEmptyReadonlyArray<Justification>>((line, rank) => {
                      const before = lineWidth(line);
                      const slack = width - before;
                      const sign = Math.sign(slack);
                      const groups = Array.map(line, (state) => {
                          const held = state.pipe(
                              ranks,
                              Record.collect((mechanism, stated) => (stated.includes(rank) ? LEVERS[mechanism](state, sign, rank) : [])),
                          );
                          return Array.partition(
                              held.flat().filter(({ capacity }) => capacity > 0),
                              Filter.fromPredicate(({ mechanism }: Lever) => Predicate.hasProperty(EXTENTS, mechanism)),
                          );
                      });
                      const total = Math.sumPrecise(groups.flat().flatMap((held) => held.map(Struct.get('capacity'))));
                      const target = Math.min(Math.abs(slack), total);
                      const placed = Array.zipWith(line, groups, (state, [, discrete]) =>
                          discrete.reduce((prior, { capacity, take }) => {
                              const amount = (target * capacity) / total;
                              const next = take(prior, amount);
                              const priorWidth = widthOf(prior);
                              const nextWidth = widthOf(next);
                              const gain = sign * (nextWidth - priorWidth);
                              return gain > 0 && gain <= amount + globalThis.Number.EPSILON * (Math.abs(priorWidth) + Math.abs(nextWidth)) ? next : prior;
                          }, state),
                      );
                      const rest = Math.max(0, target - Math.abs(lineWidth(placed) - before));
                      const shared = Math.sumPrecise(groups.flatMap(([continuous]) => continuous.map(Struct.get('capacity'))));
                      return Array.zipWith(placed, groups, (state, [continuous]) => continuous.reduce((current, { capacity, take }) => take(current, Math.min(capacity, (rest * capacity) / shared)), state));
                  }, unjustified)
                : unjustified;
        const finished = Array.map(fitted, (state) => state.finish());
        return {
            runs: Array.map(finished, Struct.pick(['shaped', 'face', 'font', 'ratios'])),
            addedWidths: Record.map(Struct.Record(Mechanism.literals, 0), (_, mechanism) => Math.sumPrecise(finished.map(({ added }) => added[mechanism]))),
        };
    };

    reshape(change: Partial<Pick<Justification, 'run' | 'words' | 'scales' | 'font'>>): Justification {
        const state = { ...this, ...change };
        const shaped = shapedOf(state);
        return new Justification({ ...state, shaped, base: bases(state, shaped) });
    }
    applyFeature(feature: Feature, limit: number) {
        const next = this.reshape({ run: { ...this.run, features: [...this.run.features, feature] } });
        const before = widthOf(this);
        const after = widthOf(next);
        const lineGain = after - before;
        return lineGain * Math.sign(limit) > 0 && Math.abs(lineGain) <= Math.abs(limit) + globalThis.Number.EPSILON * (Math.abs(before) + Math.abs(after)) ? Option.some({ next, gain: next.shaped.advance() - this.shaped.advance(), lineGain }) : Option.none();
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
                    const at = (coordinate: number) => ({ coordinate, state: this.reshape({ font: Variations.font(this.face, CharacterStyle.make({ ...this.style, variations: { ...this.style.variations, [Variations.registered.width]: coordinate } }), this.synthesis) }) });
                    const search = ({ near, far }: Record<'near' | 'far', ReturnType<typeof at>>): Justification => {
                        const middle = at((near.coordinate + far.coordinate) / 2);
                        const miss = middle.state.base.glyph - target;
                        return Math.abs(miss) <= tolerance || Math.abs(far.coordinate - near.coordinate) <= (middle.coordinate < origin ? origin - min : max - origin) / F2DOT14
                            ? Array.min(
                                  [near, middle, far],
                                  Order.mapInput(Order.Number, ({ state }: typeof middle) => Math.abs(state.base.glyph - target)),
                              ).state
                            : search(sign * miss < 0 ? { near: middle, far } : { near, far: middle });
                    };
                    const bound = at(sign > 0 ? max : min);
                    const current = Record.get(Variations.resolve(this.face, this.style), Variations.registered.width).pipe(Option.getOrElse(() => value));
                    return sign * (bound.state.base.glyph - target) > 0 ? search({ near: { coordinate: current, state: this }, far: bound }) : bound.state;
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
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && GeneralCategory.forChar(text.codePointAt(cluster) ?? 0) !== GeneralCategory.SpaceSeparator;
const divideOr = (value: number, divisor: number, fallback: number) => Option.getOrElse(Number.divide(value, divisor), () => fallback);
const shapedOf = ({ font, run, style, scales, lead }: Pick<Justification, 'font' | 'run' | 'style' | 'scales' | 'lead'>) => {
    const raw = ShapedText.of(font, run, style);
    return ShapedText.make({
        ...raw,
        glyphs: raw.glyphs.map((glyph, at) => {
            const scaled = UndefinedOr.match(scales.get(glyph.cluster), { onUndefined: () => glyph, onDefined: (scale) => ({ ...rescaled(glyph, scale), xAdvance: glyph.xAdvance * scale }) });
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
const widths = ({ base, paragraph: { spacing }, added }: Justification) => Record.map(EXTENTS, (extent, axis) => extent(base) * spacing[axis].desired + added[axis]);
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
        kashida: Array.dedupe(category.kashida?.ranks(state.paragraph) ?? []),
    };
};
const LEVERS: Record<Mechanism, (state: Justification, sign: number, rank: number) => readonly Lever[]> = {
    ...Record.map(EXTENTS, (extent, axis) => ({ paragraph, base }: Justification, sign: number): readonly Lever[] => {
        const { min, desired, max } = paragraph.spacing[axis];
        return [{ mechanism: axis, capacity: extent(base) * (sign > 0 ? max - desired : desired - min), take: (current, amount) => current.gain(axis, sign * amount) }];
    }),
    alternates: (state, sign) =>
        alternate(state.style).pipe(
            Option.filter(() => sign > 0),
            Option.map((value): Lever => {
                const feature = new Feature(Layout.justificationAlternates, value);
                return {
                    mechanism: 'alternates',
                    capacity: Option.match(state.applyFeature(feature, globalThis.Number.POSITIVE_INFINITY), { onNone: Function.constant(0), onSome: Struct.get('lineGain') }),
                    take: (current, amount) => Option.match(current.applyFeature(feature, amount), { onNone: () => current, onSome: ({ next, gain }) => next.gain('alternates', gain) }),
                };
            }),
            Option.toArray,
        ),
    ligatures: ({ font, style, run, words, paragraph }, sign) => {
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
            .toSorted(Order.mapInput(Order.flip(Order.Number), ({ gain }) => gain));
        return [
            {
                mechanism: 'ligatures',
                capacity: Math.sumPrecise(toggles.map(Struct.get('gain'))),
                take: (current, amount) => toggles.reduce((applied, { feature }) => Option.match(applied.applyFeature(feature, sign * (amount - Math.abs(widthOf(applied) - widthOf(current)))), { onNone: () => applied, onSome: ({ next, gain }) => next.gain('ligatures', gain) }), current),
            },
        ];
    },
    kashida: (state, sign, rank) => (sign > 0 ? Kashida.mechanisms(state, rank) : []),
};
const spanOf = (run: Item['run']) => Option.getOrElse(run.item, () => Span.of(run.text));
const extent = (items: Array.NonEmptyReadonlyArray<Item>) => Span.make({ start: spanOf(Array.headNonEmpty(items).run).start, end: spanOf(Array.lastNonEmpty(items).run).end });
const halt = ({ span }: Unit) => new Feature('halt', 1, span.start, span.end);
const row = (index: number, kerning: number) => ({ index, length: 1, kerning, stated: 0, baselineShift: 0 });
const classed =
    (kind: Class) =>
    ({ face, style }: Item, before: Unit, after: Unit) =>
        Array.contains([before.kind, after.kind], 'ideograph') && Array.contains([before.kind, after.kind], kind) ? Option.some(style.autospace.size * face.aspect('ic-width')) : Option.none();
const CONTEXTS = {
    'ideograph-alpha': classed('letter'),
    'ideograph-numeric': classed('numeral'),
    punctuation: ({ face, font, style }, before, after) =>
        Array.findFirst(
            [
                { spaces: FRENCH.before.get(after.codePoint), beside: before },
                { spaces: FRENCH.after.get(before.codePoint), beside: after },
            ],
            ({ spaces, beside }) => Option.filter(Option.fromUndefinedOr(spaces), () => !SEPARATORS.contains(GeneralCategory.forChar(beside.codePoint))),
        ).pipe(
            Option.filter(() => Option.exists(style.language, (tag) => new Intl.Locale(tag).language === 'fr')),
            Option.flatMap((spaces) => Array.findFirst(spaces, (codePoint) => face.glyph(codePoint))),
            Option.map((glyph) => font.em(font.font.glyphHAdvance(glyph))),
        ),
} as const satisfies Record<Spaced['contexts'][number], (item: Item, before: Unit, after: Unit) => Option.Option<number>>;
const spacing = (item: Item, { line, bounds }: { readonly line: Array.NonEmptyReadonlyArray<Item>; readonly bounds: Span }) => {
    const { face, font, style, run, words } = item;
    const { text } = run;
    const span = spanOf(run);
    const within = extent(line);
    const { start, adjacent, end } = SPACING_TRIM.match(style.spacingTrim, {
        Positions: (positions) => positions,
        TrimAll: () => SPACING_TRIM.cases.Positions.make({ start: 'space-start', adjacent: 'space-adjacent', end: 'space-end' }),
        Auto: () => SPACING_TRIM.cases.Positions.make({ start: 'space-first', end: 'trim-end' }),
    });
    const { contexts, replaced } = CharacterStyle.fields.autospace.schema.fields.spacing.schema.match(style.autospace.spacing, {
        None: () => ({ contexts: Array.empty<Spaced['contexts'][number]>(), replaced: EXISTING.insert }),
        Spaced: (setting) => ({ contexts: setting.contexts, replaced: EXISTING[setting.existing] }),
        Auto: () => ({ contexts: Struct.keys(CONTEXTS), replaced: EXISTING.insert }),
    });
    const held = (tag: string) => face.layout.features.some((feature) => feature.tag === tag);
    const halving = held('halt') && Record.every(style.resolveFeatures(false), (value, tag) => value === 0 || !WIDTHS.has(tag));
    const contextual = halving && TRIMS.adjacent[adjacent] && held('chws');
    const near = (offset: number) =>
        Option.liftPredicate(offset, (at) => bounds.contains(at)).pipe(
            Option.flatMapNullishOr((at) => CLUSTERS(words).containing(at)),
            Option.map(({ index, segment }) => Span.make({ start: index, end: index + segment.length })),
        );
    const before = Option.filter(near(span.start - 1), (previous) => previous.end <= span.start);
    const first = near(span.end);
    const second = first.pipe(
        Option.filter((next) => Array.contains(replaced, text.codePointAt(next.start) ?? 0)),
        Option.flatMap((next) => near(next.end)),
    );
    const window = Span.make({
        start: Option.getOrElse(before, () => span).start,
        end: second.pipe(
            Option.orElse(() => first),
            Option.getOrElse(() => span),
        ).end,
    });
    const glyphs = new Map(halving ? ShapedText.of(font, { ...run, item: Option.some(window), kerns: [] }, style).glyphs.map(({ cluster, glyph }) => [cluster, glyph] as const) : []);
    const units = [...Option.toArray(before), ...Span.graphemes(text, span), ...Array.getSomes([first, second])].map((cluster): Unit => {
        const own = Option.getOrElse(
            Array.findFirst(line, (each) => spanOf(each.run).contains(cluster.start)),
            () => item,
        );
        const codePoint = text.codePointAt(cluster.start) ?? 0;
        const ink = Option.fromUndefinedOr(glyphs.get(cluster.start)).pipe(
            Option.filter(() => own === item),
            Option.orElse(() => Option.filter(own.face.glyph(codePoint), () => halving)),
            Option.flatMap((glyph) => Option.map(Option.fromUndefinedOr(own.font.font.glyphExtents(glyph)), ({ xBearing, width }) => ({ advance: own.font.font.glyphHAdvance(glyph), left: xBearing, right: xBearing + width }))),
        );
        return { span: cluster, codePoint, kind: CharacterClass.of(cluster.slice(text), { language: own.style.language, ink }), size: own.style.size, level: Option.match(own.run.direction, { onNone: () => 0, onSome: Direction.level }) };
    });
    const inner = units.filter((unit) => span.contains(unit.span.start));
    const edges = Record.map({ opening: Array.head(inner), closing: Array.last(inner) }, (edge, kind) =>
        edge.pipe(
            Option.filter((unit) => halving && unit.kind === kind),
            Option.map(halt),
            Option.toArray,
        ),
    );
    const gap = (left: Unit, right: Unit) => Array.findFirst(contexts, (context) => CONTEXTS[context](item, left, right));
    const rows = [
        ...Array.window(units, 2).flatMap(([left, right]) =>
            span.contains(left.span.start) && left.level <= right.level
                ? gap(left, right).pipe(
                      Option.map((width) => row(right.span.start, width)),
                      Option.toArray,
                  )
                : [],
        ),
        ...Array.window(units, 3).flatMap(([left, middle, right]) =>
            Array.contains(replaced, middle.codePoint)
                ? Option.toArray(gap(left, right)).flatMap((width) =>
                      Array.getSomes([
                          span.contains(left.span.start) ? Option.some(row(middle.span.start, width)) : Option.none(),
                          face.advance(middle.codePoint).pipe(
                              Option.filter(() => span.contains(middle.span.start)),
                              Option.map((advance) => row(middle.span.end, -advance)),
                          ),
                      ]),
                  )
                : [],
        ),
    ];
    return {
        features: [
            ...(contextual ? [new Feature('chws', 1, span.start, span.end)] : []),
            ...units
                .filter(
                    (unit, at) =>
                        halving &&
                        span.contains(unit.span.start) &&
                        (style.spacingTrim._tag === 'TrimAll'
                            ? HALVED.has(unit.kind)
                            : TRIMS.adjacent[adjacent] &&
                              Option.exists(Option.fromUndefinedOr(COLLAPSE[unit.kind]), ({ offset, beside }) => Option.exists(Array.get(units, at + offset), (next) => within.contains(next.span.start) && !(contextual && span.contains(next.span.start)) && (beside[next.kind]?.(next.size, unit.size) ?? false)))),
                )
                .map(halt),
        ],
        kerns: rows,
        enclosed: rows.filter(({ index }) => index < span.end),
        lead: Option.all([Option.flatMap(before, () => Array.head(units)), Array.head(inner)]).pipe(
            Option.filter(([left, right]) => left.level > right.level),
            Option.flatMap(([left, right]) => gap(left, right)),
            Option.getOrElse(() => 0),
        ),
        start: (leading: boolean) => (TRIMS.start[start](leading) ? edges.opening : []),
        end: Record.map(TRIMS.end[end], (trimmed) => (trimmed ? edges.closing : [])),
    };
};
const prepare = (item: Item, paragraph: ParagraphStyle, { features, kerns, lead }: Pick<ReturnType<typeof spacing>, 'features' | 'kerns' | 'lead'>): Justification => {
    const placed = {
        ...item,
        paragraph,
        run: {
            ...item.run,
            features: [...alternate(item.style).pipe(Option.as(new Feature(Layout.justificationAlternates, 0)), Option.toArray), ...item.run.features, ...features],
            kerns: [...kerns, ...item.run.kerns],
        },
        scales: new Map<number, number>(),
        lead: lead * item.style.size,
    };
    const shaped = shapedOf(placed);
    const state = new Justification({ ...placed, shaped, base: bases(placed, shaped), added: Struct.Record(Mechanism.literals, 0) });
    return CATEGORIES[item.script.spacing].kashida?.prepare(state) ?? state;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Justification };
