import { Array, Data, Function, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { Feature, type Font } from 'harfbuzzjs';
import { Kashida } from '#/composition/kashida';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { ShapedText } from '#/shaping/shaped-text';
import { ScriptFamily } from '#/text/script-family';
import { Span } from '#/text/span';
import { TextStyle } from '#/text/style';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

interface Item {
    readonly face: Face;
    readonly run: typeof ShapedText.Run.Type;
    readonly settings: TextStyle;
    readonly scriptFamily: Option.Option<ScriptFamily>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORD_SPACE = /^[\u{20}\u{A0}]$/u;
const SPACE_SEPARATOR = /^\p{Zs}$/u;
const BY_SPAN_START = Order.mapInput(Order.Number, (span: Span) => span.start);
const SCRIPTS = { latin: undefined, 'perso-arabic': Kashida } as const satisfies Record<ScriptFamily, unknown>;

// --- [MODELS] --------------------------------------------------------------------------

const Mechanism = Schema.Literals([...Struct.keys(TextStyle.fields.spacing.schema.fields), 'alternates', 'kashida']);
class Justification extends Data.Class<
    Item & {
        readonly shaped: ShapedText;
        readonly base: { readonly word: number; readonly slots: ReadonlySet<number>; readonly space: number; readonly glyph: number };
        readonly scales: ReadonlyMap<number, number>;
        readonly added: Record.ReadonlyRecord<typeof Mechanism.Type, number>;
        readonly amounts: Record.ReadonlyRecord<keyof TextStyle['spacing'], number>;
    }
> {
    static readonly Mechanism = Mechanism;
    static readonly measureWidth = (items: Array.NonEmptyReadonlyArray<Item>) => lineWidth(Array.map(items, prepare));
    static readonly justify = (items: Array.NonEmptyReadonlyArray<Item>, width: number, justified: boolean) => {
        const unjustified = Array.map(items, prepare);
        const order = Array.dedupe(
            unjustified
                .flatMap((run) => [
                    ...Record.values(Struct.omit(run.settings.justification, ['words'])),
                    ...Array.getSomes(ScriptFamily.literals.map((family) => Option.fromUndefinedOr(run.settings.justification.words[family]))),
                    ...run.scriptFamily.pipe(scriptJustification, Option.match({ onNone: Array.empty, onSome: (rule) => rule.ranks(run.settings) })),
                ])
                .toSorted(Order.Number),
        );
        const finished = Array.map(
            justified || width < lineWidth(unjustified)
                ? order.reduce<Array.NonEmptyReadonlyArray<Justification>>((line, rank) => {
                      const before = lineWidth(line);
                      const slack = width - before;
                      const stretching = slack >= 0;
                      const group = line
                          .flatMap((justification, index) => {
                              const { base, settings, scriptFamily } = justification;
                              const spacings = Record.collect(
                                  {
                                      word: { at: Option.match(scriptFamily, { onNone: () => settings.justification.word, onSome: (family) => settings.justification.words[family] ?? settings.justification.word }), range: settings.spacing.word, extent: base.word },
                                      letter: { at: settings.justification.letter, range: settings.spacing.letter, extent: base.slots.size * base.space },
                                      glyph: { at: settings.justification.glyph, range: settings.spacing.glyph, extent: base.glyph },
                                  },
                                  (key, row) => ({ key, ...row }),
                              )
                                  .filter(({ at }) => at === rank)
                                  .map(({ key, range, extent }) => ({
                                      capacity: extent * (stretching ? range.max - range.desired : range.desired - range.min),
                                      continuous: true,
                                      take: (item: Justification, amount: number) => item.adjustSpacing(key, stretching ? amount : -amount),
                                  }));
                              const alternates = Option.filter(alternate(settings), () => stretching && settings.justification.alternates === rank).pipe(
                                  Option.map((value) => new Feature(Layout.justificationAlternates, value)),
                                  Option.match({
                                      onNone: Array.empty,
                                      onSome: (feature) => [
                                          {
                                              capacity: Option.match(justification.applyFeature(feature, globalThis.Number.POSITIVE_INFINITY), { onNone: Function.constant(0), onSome: Struct.get('lineGain') }),
                                              continuous: false,
                                              take: (current: Justification, amount: number) => Option.match(current.applyFeature(feature, amount), { onNone: () => current, onSome: ({ next, gain }) => next.gain('alternates', gain) }),
                                          },
                                      ],
                                  }),
                              );
                              const scripted = scriptJustification(scriptFamily).pipe(
                                  Option.filter(() => stretching),
                                  Option.match({ onNone: Array.empty, onSome: (rule) => rule.mechanisms(justification, rank) }),
                              );
                              return [...spacings, ...alternates, ...scripted].map((mechanism) => ({ ...mechanism, index }));
                          })
                          .filter((mechanism) => mechanism.capacity > 0);
                      const total = Math.sumPrecise(group.map(Struct.get('capacity')));
                      const target = Math.min(Math.abs(slack), total);
                      const [continuous, discrete] = Array.partition(group, (mechanism) => (mechanism.continuous ? Result.succeed(mechanism) : Result.fail(mechanism)));
                      const placed = discrete.reduce((current, { index, capacity, take }) => {
                          const amount = (target * capacity) / total;
                          const prior = Array.getUnsafe(current, index);
                          const next = take(prior, amount);
                          const [priorWidth, nextWidth] = [widthOf(prior), widthOf(next)];
                          const gain = nextWidth - priorWidth;
                          return gain > 0 && gain <= amount + globalThis.Number.EPSILON * (Math.abs(priorWidth) + Math.abs(nextWidth)) ? Array.map(current, (item, at) => (at === index ? next : item)) : current;
                      }, line);
                      const rest = Math.max(0, target - Math.abs(lineWidth(placed) - before));
                      const shared = Math.sumPrecise(continuous.map(Struct.get('capacity')));
                      return continuous.reduce((current, { index, capacity, take }) => Array.map(current, (item, at) => (at === index ? take(item, Math.min(capacity, (rest * capacity) / shared)) : item)), placed);
                  }, unjustified)
                : unjustified,
            (justification) => {
                const { spacing } = justification.settings;
                const measured = widths(justification);
                const widening = divideOr(measured.glyph, justification.base.glyph, spacing.glyph.desired);
                const set = Array.findFirst(justification.face.axes, ({ tag }) => tag === 'wdth').pipe(
                    Option.filter(() => widening !== 1),
                    Option.match({ onNone: () => justification, onSome: ({ value }) => justification.reshape(justification.run, justification.scales, justification.face.instance({ wdth: value * widening })) }),
                );
                const { base, shaped } = set;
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
                const added = { ...justification.added, word: measured.word - justification.base.word, letter: measured.letter, glyph: measured.glyph - justification.base.glyph };
                return { shaped: ShapedText.make({ text: shaped.text, span: shaped.span, size: shaped.size, glyphs, missing: shaped.missing }), ratios: { word: divideOr(measured.word, justification.base.word, spacing.word.desired), letter: divideOr(slot, base.space, spacing.letter.desired), glyph: widening }, added };
            },
        );
        return {
            runs: Array.map(finished, Struct.pick(['shaped', 'ratios'])),
            addedWidths: Record.map(Struct.Record(Mechanism.literals, 0), (_, mechanism) => Math.sumPrecise(finished.map(({ added }) => added[mechanism]))),
        };
    };

    reshape(run: Item['run'], scales: ReadonlyMap<number, number> = this.scales, font: Font = this.face.font): Justification {
        const raw = ShapedText.of({ font, em: (units) => this.face.em(units) }, run, this.settings.character());
        const shaped =
            scales.size === 0
                ? raw
                : ShapedText.make({ text: raw.text, span: raw.span, size: raw.size, glyphs: raw.glyphs.map((glyph) => Option.match(Option.fromUndefinedOr(scales.get(glyph.cluster)), { onNone: () => glyph, onSome: (scale) => ({ ...rescaled(glyph, scale), xAdvance: glyph.xAdvance * scale }) })), missing: raw.missing });
        return new Justification({ ...this, run, scales, shaped, base: bases({ face: this.face, scriptFamily: this.scriptFamily, run }, shaped) });
    }
    applyFeature(feature: Feature, limit: number) {
        const next = this.reshape({ ...this.run, features: [...this.run.features, feature] });
        const [before, after] = [widthOf(this), widthOf(next)];
        const lineGain = after - before;
        return Option.liftPredicate({ next, gain: next.shaped.advance() - this.shaped.advance(), lineGain }, () => lineGain > 0 && lineGain <= limit + globalThis.Number.EPSILON * (Math.abs(before) + Math.abs(after)));
    }
    adjustSpacing(axis: keyof TextStyle['spacing'], amount: number) {
        return new Justification({ ...this, amounts: { ...this.amounts, [axis]: this.amounts[axis] + amount } });
    }
    gain(mechanism: typeof Mechanism.Type, width: number) {
        return new Justification({ ...this, added: { ...this.added, [mechanism]: this.added[mechanism] + width } });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scriptJustification = (scriptFamily: Item['scriptFamily']) => Option.flatMapNullishOr(scriptFamily, (family) => SCRIPTS[family]);
const alternate = (settings: TextStyle) => Option.filter(Record.get(settings.features, Layout.justificationAlternates), Number.isGreaterThan(0));
const rescaled = (glyph: ShapedText['glyphs'][number], ratio: number): ShapedText['glyphs'][number] => ({ ...glyph, xOffset: glyph.xOffset * ratio, scale: glyph.scale * ratio, extents: Option.map(glyph.extents, (box) => ({ ...box, xBearing: box.xBearing * ratio, width: box.width * ratio })) });
const isWordSpace = (text: string, cluster: number) => WORD_SPACE.test(text.charAt(cluster));
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && !SPACE_SEPARATOR.test(text.charAt(cluster));
const divideOr = (value: number, divisor: number, fallback: number) => Option.getOrElse(Number.divide(value, divisor), () => fallback);
const bases = ({ face, scriptFamily, run }: Pick<Item, 'face' | 'scriptFamily' | 'run'>, shaped: ShapedText) => {
    const { text } = shaped;
    const words = Words.of(text, []);
    const joined = [...words.numbers(Span.of(text)), ...scriptFamily.pipe(scriptJustification, Option.match({ onNone: Array.empty, onSome: (rule) => rule.joins(words) }))];
    const spans = Option.match(run.item, { onNone: () => joined, onSome: (slice) => joined.filter((span) => span.overlaps(slice)) }).toSorted(BY_SPAN_START);
    const placed = Array.filterMap(shaped.glyphs, (each, at) => (isLetter(text, each) ? Result.succeed({ at, cluster: each.cluster, xAdvance: each.xAdvance }) : Result.failVoid));
    const pairs = Array.window(placed, 2);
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
        space: Option.getOrElse(face.advance(0x20), Function.constant(0)),
        glyph: Math.sumPrecise(placed.map(Struct.get('xAdvance'))),
    };
};
const widths = ({ base, settings: { spacing }, amounts }: Justification) => ({ word: base.word * spacing.word.desired + amounts.word, letter: base.slots.size * base.space * spacing.letter.desired + amounts.letter, glyph: base.glyph * spacing.glyph.desired + amounts.glyph });
const widthOf = (justification: Justification) => {
    const { word, letter, glyph } = widths(justification);
    return justification.shaped.advance() + word - justification.base.word + letter + glyph - justification.base.glyph;
};
const lineWidth = (line: Array.NonEmptyReadonlyArray<Justification>) => Math.sumPrecise(line.map(widthOf));
const prepare = (item: Item): Justification => {
    const run = {
        ...item.run,
        features: [
            ...alternate(item.settings).pipe(
                Option.map(() => new Feature(Layout.justificationAlternates, 0)),
                Option.toArray,
            ),
            ...item.run.features,
        ],
    };
    const shaped = ShapedText.of(item.face, run, item.settings.character());
    const justification = new Justification({ ...item, run, shaped, base: bases({ ...item, run }, shaped), scales: new Map(), added: Struct.Record(Mechanism.literals, 0), amounts: { word: 0, letter: 0, glyph: 0 } });
    return item.scriptFamily.pipe(scriptJustification, Option.match({ onNone: () => justification, onSome: (rule) => rule.prepare(justification) }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Justification };
