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

type Mechanism = ReturnType<ScriptJustification['mechanisms']>[number];
interface Item {
    readonly face: Face;
    readonly run: typeof ShapedText.Run.Type;
    readonly settings: TextStyle;
    readonly scriptFamily: Option.Option<typeof ScriptFamily.Type>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORD_SPACE_CODE_POINT = 0x20;
const WORD_SPACE = /^[\u{20}\u{A0}]$/u;
const SPACE_SEPARATOR = /^\p{Zs}$/u;
const BY_SPAN_START = Order.mapInput(Order.Number, (span: Span) => span.start);
const SPACINGS = Struct.keys(TextStyle.fields.spacing.schema.fields);
const MECHANISMS = [...SPACINGS, 'alternates', ...Array.getSomes(Record.values(ScriptJustification).map(Option.fromUndefinedOr)).map(Struct.get('mechanism'))];

// --- [MODELS] --------------------------------------------------------------------------

class Justification extends Data.Class<
    Item & {
        readonly shaped: ShapedText;
        readonly base: ReturnType<typeof bases>;
        readonly scales: ReadonlyMap<number, number>;
        readonly added: Record.ReadonlyRecord<string, number>;
        readonly amounts: Record.ReadonlyRecord<(typeof SPACINGS)[number], number>;
    }
> {
    static readonly measureWidth = (items: Array.NonEmptyReadonlyArray<Item>) => lineWidth(Array.map(items, prepare));
    static readonly justify = (items: Array.NonEmptyReadonlyArray<Item>, width: number, justified: boolean) => {
        const unjustified = Array.map(items, prepare);
        const order = Array.dedupe(
            unjustified
                .flatMap((run) => {
                    const ranks = run.scriptFamily.pipe(scriptJustification, Option.match({ onNone: Array.empty, onSome: (rule) => rule.ranks(run.settings) }));
                    return [...Record.values(Struct.omit(run.settings.justification, ['words'])), ...Array.getSomes(ScriptFamily.literals.map((family) => Option.fromUndefinedOr(run.settings.justification.words[family]))), ...ranks];
                })
                .toSorted(Order.Number),
        );
        const distributed = justified || width < lineWidth(unjustified) ? order.reduce<Array.NonEmptyReadonlyArray<Justification>>((line, rank) => distribute(line, rank, width), unjustified) : unjustified;
        const finished = Array.map(distributed, finish);
        return {
            runs: Array.map(finished, ({ shaped, ratios }) => ({ shaped, ratios })),
            addedWidths: Record.map(Struct.Record(MECHANISMS, 0), (_, mechanism) => Math.sumPrecise(finished.map(({ added }) => added[mechanism] ?? 0))),
        };
    };

    reshape(run: Item['run'], scales: ReadonlyMap<number, number> = this.scales, font: Font = this.face.font): Justification {
        const raw = ShapedText.of({ font, em: this.face.em }, run, this.settings);
        const shaped =
            scales.size === 0
                ? raw
                : ShapedText.make({
                      text: raw.text,
                      glyphs: raw.glyphs.map((glyph) => {
                          const scale = scales.get(glyph.cluster);
                          return scale === undefined ? glyph : { ...rescaled(glyph, scale), xAdvance: glyph.xAdvance * scale };
                      }),
                      missing: raw.missing,
                  });
        return new Justification({ ...this, run, scales, shaped, base: bases({ face: this.face, scriptFamily: this.scriptFamily, run }, shaped) });
    }
    applyFeature(feature: Feature, limit: number) {
        const next = this.reshape({ ...this.run, features: [...this.run.features, feature] });
        return Option.liftPredicate({ next, gain: next.shaped.advance - this.shaped.advance }, ({ gain }) => gain > 0 && gain <= limit);
    }
    addedWidth(mechanism: string) {
        return this.added[mechanism] ?? 0;
    }
    gain(mechanism: string, width: number) {
        return new Justification({ ...this, added: { ...this.added, [mechanism]: this.addedWidth(mechanism) + width } });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

const scriptJustification = (scriptFamily: Item['scriptFamily']) => Option.flatMapNullishOr(scriptFamily, (family) => ScriptJustification[family]);
const alternate = (settings: TextStyle) => Option.filter(Record.get(settings.features, Layout.justificationAlternates), Number.isGreaterThan(0));
const rescaled = (glyph: ShapedText['glyphs'][number], ratio: number): ShapedText['glyphs'][number] => ({ ...glyph, xOffset: glyph.xOffset * ratio, scale: glyph.scale * ratio, extents: Option.map(glyph.extents, (box) => ({ ...box, xBearing: box.xBearing * ratio, width: box.width * ratio })) });
const isWordSpace = (text: string, cluster: number) => WORD_SPACE.test(text.charAt(cluster));
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && !SPACE_SEPARATOR.test(text.charAt(cluster));
const bases = ({ face, scriptFamily, run }: Pick<Item, 'face' | 'scriptFamily' | 'run'>, shaped: ShapedText) => {
    const { text } = shaped;
    const joins = scriptFamily.pipe(scriptJustification, Option.match({ onNone: Array.empty, onSome: (rule) => rule.joins(text) }));
    const joined = [...Span.numerals(text), ...joins];
    const relevant = Option.match(run.item, { onNone: () => joined, onSome: (slice) => joined.filter((span) => span.overlaps(slice)) });
    const spans = relevant.toSorted(BY_SPAN_START);
    const placed = Array.filterMap(shaped.glyphs, (each, at) => (isLetter(text, each) ? Result.succeed({ at, cluster: each.cluster, xAdvance: each.xAdvance }) : Result.failVoid));
    const pairs = Array.window(placed, 2);
    const ordered = spans.length === 0 ? pairs : pairs.toSorted((left, right) => Math.min(left[0].cluster, left[1].cluster) - Math.min(right[0].cluster, right[1].cluster));
    const [, slotIndices] = Array.mapAccum(ordered, 0, (cursor, [before, after]) => {
        const low = Math.min(before.cluster, after.cluster);
        const at = Option.match(
            Array.findFirstIndex(spans.slice(cursor), ({ end }) => end > low),
            { onNone: () => spans.length, onSome: (offset) => cursor + offset },
        );
        const span = spans[at];
        const linked = span !== undefined && span.contains(before.cluster) && span.contains(after.cluster);
        return [at, linked ? Option.none<number>() : Option.some(before.at)] as const;
    });
    return {
        word: Math.sumPrecise(shaped.glyphs.filter(({ cluster }) => isWordSpace(text, cluster)).map(Struct.get('xAdvance'))),
        slots: new Set(Array.getSomes(slotIndices)),
        space: Option.getOrElse(face.advance(WORD_SPACE_CODE_POINT), Function.constant(0)),
        glyph: Math.sumPrecise(placed.map(Struct.get('xAdvance'))),
    };
};
const widths = ({ base, settings: { spacing }, amounts }: Justification) => ({
    word: base.word * spacing.word.desired + amounts.word,
    letter: base.slots.size * base.space * spacing.letter.desired + amounts.letter,
    glyph: base.glyph * spacing.glyph.desired + amounts.glyph,
});
const widthOf = (justification: Justification) => {
    const { word, letter, glyph } = widths(justification);
    return justification.shaped.advance + word - justification.base.word + letter + glyph - justification.base.glyph;
};
const lineWidth = (line: Array.NonEmptyReadonlyArray<Justification>) => Math.sumPrecise(line.map(widthOf));
const prepare = (item: Item): Justification => {
    const { run, settings } = item;
    const featured = { ...run, features: Option.isSome(alternate(settings)) ? [new Feature(Layout.justificationAlternates, 0), ...run.features] : run.features };
    const formatted = ShapedText.formatDigits(featured, settings);
    const shaped = ShapedText.of(item.face, formatted, settings);
    const justification = new Justification({ ...item, run: formatted, shaped, base: bases({ ...item, run: formatted }, shaped), scales: new Map(), added: {}, amounts: { word: 0, letter: 0, glyph: 0 } });
    return item.scriptFamily.pipe(scriptJustification, Option.match({ onNone: () => justification, onSome: (rule) => rule.prepare(justification) }));
};

// --- [DISTRIBUTION]

const alternates = (justification: Justification, rank: number): readonly Mechanism[] =>
    Option.filter(alternate(justification.settings), () => justification.settings.justification.alternates === rank).pipe(
        Option.match({
            onNone: Array.empty,
            onSome: (value) => {
                const feature = new Feature(Layout.justificationAlternates, value);
                return [
                    {
                        capacity: Option.match(justification.applyFeature(feature, globalThis.Number.POSITIVE_INFINITY), { onNone: Function.constant(0), onSome: Struct.get('gain') }),
                        continuous: false,
                        take: (current: Justification, amount: number) => Option.match(current.applyFeature(feature, amount), { onNone: () => current, onSome: ({ next, gain }) => next.gain('alternates', gain) }),
                    },
                ];
            },
        }),
    );
const spacings = ({ base, settings, scriptFamily }: Justification, rank: number, stretching: boolean): readonly Mechanism[] => {
    const { spacing, justification: ranked } = settings;
    const sign = stretching ? 1 : -1;
    const wordRank = Option.match(scriptFamily, { onNone: () => ranked.word, onSome: (family) => ranked.words[family] ?? ranked.word });
    return Record.collect({ word: { at: wordRank, range: spacing.word, width: base.word }, letter: { at: ranked.letter, range: spacing.letter, width: base.slots.size * base.space }, glyph: { at: ranked.glyph, range: spacing.glyph, width: base.glyph } }, (key, row) => ({ key, ...row }))
        .filter(({ at }) => at === rank)
        .map(({ key, range, width }) => ({
            capacity: width * (stretching ? range.max - range.desired : range.desired - range.min),
            continuous: true,
            take: (current: Justification, amount: number) => new Justification({ ...current, amounts: { ...current.amounts, [key]: current.amounts[key] + sign * amount } }),
        }));
};
const applied = (line: Array.NonEmptyReadonlyArray<Justification>, { index, take }: Mechanism & { readonly index: number }, amount: number) => Array.map(line, (justification, at) => (at === index ? take(justification, amount) : justification));
const distribute = (line: Array.NonEmptyReadonlyArray<Justification>, rank: number, width: number) => {
    const before = lineWidth(line);
    const slack = width - before;
    const stretching = slack >= 0;
    const group = line
        .flatMap((justification, index) => {
            const extra = stretching ? [...alternates(justification, rank), ...justification.scriptFamily.pipe(scriptJustification, Option.match({ onNone: Array.empty, onSome: (rule) => rule.mechanisms(justification, rank) }))] : [];
            return [...spacings(justification, rank, stretching), ...extra].map((mechanism) => ({ ...mechanism, index }));
        })
        .filter((mechanism) => mechanism.capacity > 0);
    const total = Math.sumPrecise(group.map(Struct.get('capacity')));
    const target = Math.min(Math.abs(slack), total);
    const [continuous, discrete] = Array.partition(group, (mechanism) => (mechanism.continuous ? Result.succeed(mechanism) : Result.fail(mechanism)));
    const placed = discrete.reduce((current, { index, capacity, take }) => {
        const amount = (target * capacity) / total;
        const prior = Array.getUnsafe(current, index);
        const next = take(prior, amount);
        const priorWidth = widthOf(prior);
        const nextWidth = widthOf(next);
        const gain = nextWidth - priorWidth;
        const tolerance = globalThis.Number.EPSILON * (Math.abs(priorWidth) + Math.abs(nextWidth));
        return gain > 0 && gain <= amount + tolerance ? Array.map(current, (item, at) => (at === index ? next : item)) : current;
    }, line);
    const rest = Math.max(0, target - Math.abs(lineWidth(placed) - before));
    const shared = Math.sumPrecise(continuous.map(Struct.get('capacity')));
    return continuous.reduce((current, mechanism) => applied(current, mechanism, Math.min(mechanism.capacity, (rest * mechanism.capacity) / shared)), placed);
};

// --- [FINISHING]

const finishMark = (previous: { readonly cluster: number; readonly addedAdvance: number }, each: ShapedText['glyphs'][number], scaled: ShapedText['glyphs'][number]) => [previous, { ...scaled, xOffset: scaled.xOffset - (each.cluster >= previous.cluster ? previous.addedAdvance : 0) }] as const;

const finishAdvance = (
    each: ShapedText['glyphs'][number],
    scaled: ShapedText['glyphs'][number],
    at: number,
    context: {
        readonly text: string;
        readonly scale: number;
        readonly wordRatio: number;
        readonly slot: number;
        readonly slots: ReadonlySet<number>;
    },
) => {
    const letter = isLetter(context.text, each);
    const ratio = letter ? context.scale : 1;
    const adjusted = !letter && isWordSpace(context.text, each.cluster) ? context.wordRatio : ratio;
    const xAdvance = each.xAdvance * adjusted + (context.slots.has(at) ? context.slot : 0);
    return [
        { cluster: each.cluster, addedAdvance: xAdvance - each.xAdvance * context.scale },
        { ...scaled, xAdvance },
    ] as const;
};

const finish = (justification: Justification) => {
    const [original, spacing] = [justification.base, justification.settings.spacing];
    const { word: spaces, letter: letterWidth, glyph: glyphWidth } = widths(justification);
    const widening = Option.getOrElse(Number.divide(glyphWidth, original.glyph), Function.constant(spacing.glyph.desired));
    const wdth = widening === 1 ? Option.none() : Array.findFirst(justification.face.axes, ({ tag }) => tag === 'wdth');
    const set = Option.match(wdth, { onNone: () => justification, onSome: ({ value }) => justification.reshape(justification.run, justification.scales, justification.face.instance({ wdth: value * widening })) });
    const { base } = set;
    const scale = Option.getOrElse(Number.divide(glyphWidth, base.glyph), Function.constant(1));
    const wordRatio = Option.getOrElse(Number.divide(spaces, base.word), Function.constant(spacing.word.desired));
    const slot = Option.getOrElse(Number.divide(letterWidth, base.slots.size), Function.constant(0));
    const { text } = set.shaped;
    const context = { text, scale, wordRatio, slot, slots: base.slots };
    const [, glyphs] = Array.mapAccum(set.shaped.glyphs, { cluster: 0, addedAdvance: 0 }, (previous, each, at) => {
        const scaled = rescaled(each, scale);
        return each.xAdvance === 0 || each.class === 'MARK' ? finishMark(previous, each, scaled) : finishAdvance(each, scaled, at, context);
    });
    const added: Record.ReadonlyRecord<string, number> = { ...justification.added, word: spaces - original.word, letter: letterWidth, glyph: glyphWidth - original.glyph };
    return {
        shaped: ShapedText.make({ text, glyphs, missing: set.shaped.missing }),
        ratios: {
            word: Option.getOrElse(Number.divide(spaces, original.word), Function.constant(spacing.word.desired)),
            letter: Option.getOrElse(Number.divide(slot, base.space), Function.constant(spacing.letter.desired)),
            glyph: widening,
        },
        added,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Justification };
