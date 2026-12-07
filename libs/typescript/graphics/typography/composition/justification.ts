import { Array, Data, Function, Number, Option, Order, Record, Result, Struct } from 'effect';
import { Feature, type Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { ScriptJustification } from '#/script-families/justification';
import { ScriptFamily } from '#/script-families/script-family';
import { ShapedText } from '#/shaping/shaped-text';
import { Span } from '#/text/span';
import { TextStyle } from '#/text/style';

// --- [TYPES] ---------------------------------------------------------------------------

interface Item {
    readonly face: Face;
    readonly run: typeof ShapedText.Run.Type;
    readonly settings: TextStyle;
    readonly scriptFamily: Option.Option<ScriptFamily>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORD_SPACE_CODE_POINT = 0x20;
const WORD_SPACE = /^[\u{20}\u{A0}]$/u;
const SPACE_SEPARATOR = /^\p{Zs}$/u;
const BY_SPAN_START = Order.mapInput(Order.Number, (span: Span) => span.start);
const MECHANISMS = [...Struct.keys(TextStyle.fields.spacing.schema.fields), 'alternates', ...Array.getSomes(Record.values(ScriptJustification).map(Option.fromUndefinedOr)).map(Struct.get('mechanism'))];

// --- [MODELS] --------------------------------------------------------------------------

class Justification extends Data.Class<
    Item & {
        readonly shaped: ShapedText;
        readonly base: { readonly word: number; readonly slots: ReadonlySet<number>; readonly space: number; readonly glyph: number };
        readonly scales: ReadonlyMap<number, number>;
        readonly added: Record.ReadonlyRecord<string, number>;
        readonly amounts: Record.ReadonlyRecord<keyof TextStyle['spacing'], number>;
    }
> {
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
        const finished = Array.map(justified || width < lineWidth(unjustified) ? order.reduce<Array.NonEmptyReadonlyArray<Justification>>((line, rank) => distribute(line, rank, width), unjustified) : unjustified, finish);
        return { runs: Array.map(finished, ({ shaped, ratios }) => ({ shaped, ratios })), addedWidths: Record.map(Struct.Record(MECHANISMS, 0), (_, mechanism) => Math.sumPrecise(finished.map(({ added }) => added[mechanism] ?? 0))) };
    };

    reshape(run: Item['run'], scales: ReadonlyMap<number, number> = this.scales, font: Font = this.face.font): Justification {
        const raw = ShapedText.of({ font, em: this.face.em }, run, this.settings);
        const glyphs = scales.size === 0 ? raw.glyphs : raw.glyphs.map((glyph) => Option.match(Option.fromUndefinedOr(scales.get(glyph.cluster)), { onNone: () => glyph, onSome: (scale) => ({ ...rescaled(glyph, scale), xAdvance: glyph.xAdvance * scale }) }));
        const shaped = scales.size === 0 ? raw : ShapedText.make({ text: raw.text, glyphs, missing: raw.missing });
        return new Justification({ ...this, run, scales, shaped, base: bases({ face: this.face, scriptFamily: this.scriptFamily, run }, shaped) });
    }
    applyFeature(feature: Feature, limit: number) {
        const next = this.reshape({ ...this.run, features: [...this.run.features, feature] });
        const [before, after] = [widthOf(this), widthOf(next)];
        const lineGain = after - before;
        return Option.liftPredicate({ next, gain: next.shaped.advance - this.shaped.advance, lineGain }, () => lineGain > 0 && lineGain <= limit + globalThis.Number.EPSILON * (Math.abs(before) + Math.abs(after)));
    }
    addedWidth(mechanism: string) {
        return this.added[mechanism] ?? 0;
    }
    gain(mechanism: string, width: number) {
        return new Justification({ ...this, added: { ...this.added, [mechanism]: this.addedWidth(mechanism) + width } });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scriptJustification = (scriptFamily: Item['scriptFamily']) => Option.flatMapNullishOr(scriptFamily, (family) => ScriptJustification[family]);
const alternate = (settings: TextStyle) => Option.filter(Record.get(settings.features, Layout.justificationAlternates), Number.isGreaterThan(0));
const rescaled = (glyph: ShapedText['glyphs'][number], ratio: number): ShapedText['glyphs'][number] => ({ ...glyph, xOffset: glyph.xOffset * ratio, scale: glyph.scale * ratio, extents: Option.map(glyph.extents, (box) => ({ ...box, xBearing: box.xBearing * ratio, width: box.width * ratio })) });
const isWordSpace = (text: string, cluster: number) => WORD_SPACE.test(text.charAt(cluster));
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && !SPACE_SEPARATOR.test(text.charAt(cluster));
const divideOr = (value: number, divisor: number, fallback: number) => Option.getOrElse(Number.divide(value, divisor), () => fallback);
const bases = ({ face, scriptFamily, run }: Pick<Item, 'face' | 'scriptFamily' | 'run'>, shaped: ShapedText) => {
    const { text } = shaped;
    const joined = [...Span.numerals(text), ...scriptFamily.pipe(scriptJustification, Option.match({ onNone: Array.empty, onSome: (rule) => rule.joins(text) }))];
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
        space: Option.getOrElse(face.advance(WORD_SPACE_CODE_POINT), Function.constant(0)),
        glyph: Math.sumPrecise(placed.map(Struct.get('xAdvance'))),
    };
};
const widths = ({ base, settings: { spacing }, amounts }: Justification) => ({ word: base.word * spacing.word.desired + amounts.word, letter: base.slots.size * base.space * spacing.letter.desired + amounts.letter, glyph: base.glyph * spacing.glyph.desired + amounts.glyph });
const widthOf = (justification: Justification) => {
    const { word, letter, glyph } = widths(justification);
    return justification.shaped.advance + word - justification.base.word + letter + glyph - justification.base.glyph;
};
const lineWidth = (line: Array.NonEmptyReadonlyArray<Justification>) => Math.sumPrecise(line.map(widthOf));
const prepare = (item: Item): Justification => {
    const { run, settings } = item;
    const formatted = ShapedText.formatDigits({ ...run, features: Option.isSome(alternate(settings)) ? [new Feature(Layout.justificationAlternates, 0), ...run.features] : run.features }, settings);
    const resolved = Option.isSome(settings.numberingSystem) ? TextStyle.make({ ...settings, numberingSystem: Option.none() }) : settings;
    const shaped = ShapedText.of(item.face, formatted, resolved);
    const justification = new Justification({ ...item, run: formatted, settings: resolved, shaped, base: bases({ ...item, run: formatted }, shaped), scales: new Map(), added: {}, amounts: { word: 0, letter: 0, glyph: 0 } });
    return item.scriptFamily.pipe(scriptJustification, Option.match({ onNone: () => justification, onSome: (rule) => rule.prepare(justification) }));
};
const alternates = (justification: Justification, rank: number) =>
    Option.filter(alternate(justification.settings), () => justification.settings.justification.alternates === rank).pipe(
        Option.match({
            onNone: Array.empty,
            onSome: (value) => {
                const feature = new Feature(Layout.justificationAlternates, value);
                return [
                    {
                        capacity: Option.match(justification.applyFeature(feature, globalThis.Number.POSITIVE_INFINITY), { onNone: Function.constant(0), onSome: Struct.get('lineGain') }),
                        continuous: false,
                        take: (current: Justification, amount: number) => Option.match(current.applyFeature(feature, amount), { onNone: () => current, onSome: ({ next, gain }) => next.gain('alternates', gain) }),
                    },
                ];
            },
        }),
    );
const spacings = ({ base, settings: { spacing, justification: ranked }, scriptFamily }: Justification, rank: number, stretching: boolean) => {
    const sign = stretching ? 1 : -1;
    const wordRank = Option.match(scriptFamily, { onNone: () => ranked.word, onSome: (family) => ranked.words[family] ?? ranked.word });
    return Record.collect({ word: { at: wordRank, range: spacing.word, width: base.word }, letter: { at: ranked.letter, range: spacing.letter, width: base.slots.size * base.space }, glyph: { at: ranked.glyph, range: spacing.glyph, width: base.glyph } }, (key, row) => ({ key, ...row }))
        .filter(({ at }) => at === rank)
        .map(({ key, range, width }) => ({ capacity: width * (stretching ? range.max - range.desired : range.desired - range.min), continuous: true, take: (current: Justification, amount: number) => new Justification({ ...current, amounts: { ...current.amounts, [key]: current.amounts[key] + sign * amount } }) }));
};
const distribute = (line: Array.NonEmptyReadonlyArray<Justification>, rank: number, width: number) => {
    const before = lineWidth(line);
    const slack = width - before;
    const stretching = slack >= 0;
    const group = line
        .flatMap((justification, index) =>
            [...spacings(justification, rank, stretching), ...(stretching ? [...alternates(justification, rank), ...justification.scriptFamily.pipe(scriptJustification, Option.match({ onNone: Array.empty, onSome: (rule) => rule.mechanisms(justification, rank) }))] : [])].map((mechanism) => ({ ...mechanism, index })),
        )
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
};
const finish = (justification: Justification) => {
    const [original, spacing] = [justification.base, justification.settings.spacing];
    const { word: spaces, letter: letterWidth, glyph: glyphWidth } = widths(justification);
    const widening = divideOr(glyphWidth, original.glyph, spacing.glyph.desired);
    const wdth = widening === 1 ? Option.none() : Array.findFirst(justification.face.axes, ({ tag }) => tag === 'wdth');
    const set = Option.match(wdth, { onNone: () => justification, onSome: ({ value }) => justification.reshape(justification.run, justification.scales, justification.face.instance({ wdth: value * widening })) });
    const { base } = set;
    const [scale, wordRatio, slot] = [divideOr(glyphWidth, base.glyph, 1), divideOr(spaces, base.word, spacing.word.desired), divideOr(letterWidth, base.slots.size, 0)];
    const { text } = set.shaped;
    const [, glyphs] = Array.mapAccum(set.shaped.glyphs, { cluster: 0, addedAdvance: 0 }, (previous, each, at) => {
        const scaled = rescaled(each, scale);
        const letter = isLetter(text, each);
        const ratio = letter ? scale : 1;
        const adjusted = !letter && isWordSpace(text, each.cluster) ? wordRatio : ratio;
        const xAdvance = each.xAdvance * adjusted + (base.slots.has(at) ? slot : 0);
        return each.xAdvance === 0 || each.class === 'MARK'
            ? ([previous, { ...scaled, xOffset: scaled.xOffset - (each.cluster >= previous.cluster ? previous.addedAdvance : 0) }] as const)
            : ([
                  { cluster: each.cluster, addedAdvance: xAdvance - each.xAdvance * scale },
                  { ...scaled, xAdvance },
              ] as const);
    });
    const added: Record.ReadonlyRecord<string, number> = { ...justification.added, word: spaces - original.word, letter: letterWidth, glyph: glyphWidth - original.glyph };
    return { shaped: ShapedText.make({ text, glyphs, missing: set.shaped.missing }), ratios: { word: divideOr(spaces, original.word, spacing.word.desired), letter: divideOr(slot, base.space, spacing.letter.desired), glyph: widening }, added };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Justification };
