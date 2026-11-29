import { Array, Data, Number, Option, Order, Record, Result, Struct, UndefinedOr } from 'effect';
import { Feature, type Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { type Behavior, behaviors } from '#/script-families/behavior';
import type { ScriptFamily } from '#/script-families/script-family';
import { numerals, words } from '#/shaping/segmentation';
import { ShapedText } from '#/shaping/shaped-text';
import { TextStyle } from '#/style/text';

// --- [TYPES] ---------------------------------------------------------------------------

interface Styled {
    readonly face: Face;
    readonly run: typeof ShapedText.Run.Type;
    readonly settings: TextStyle;
}
interface Item extends Styled {
    readonly scriptFamily: Option.Option<typeof ScriptFamily.Type>;
}
interface Mechanism {
    readonly index: number;
    readonly capacity: number;
    readonly continuous: boolean;
    readonly take: (measured: Measured, amount: number) => Measured;
}
interface JustificationBehavior {
    readonly mechanism: string;
    readonly flagged: (run: Item['run'], style: TextStyle) => Item['run'];
    readonly prepared: (measured: Measured) => Measured;
    readonly ranks: (style: TextStyle) => readonly number[];
    readonly mechanisms: (measured: Measured, rank: number) => readonly Omit<Mechanism, 'index'>[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORD_SPACE = /^[\u{20}\u{A0}]$/u;
const SPACE_SEPARATOR = /^\p{Zs}$/u;
const SPACINGS = Struct.keys(TextStyle.fields.spacing.schema.fields);
const MECHANISMS = [...SPACINGS, 'alternates', ...Record.values(behaviors).flatMap(({ justification }) => Option.toArray(Option.map(Option.fromUndefinedOr(justification), Struct.get('mechanism'))))];

// --- [MODELS] --------------------------------------------------------------------------

class Measured extends Data.Class<
    Item & {
        readonly shaped: ShapedText;
        readonly base: ReturnType<typeof bases>;
        readonly scales: ReadonlyMap<number, number>;
        readonly added: Record.ReadonlyRecord<string, number>;
        readonly amounts: Record.ReadonlyRecord<'words' | 'letter' | 'glyph', number>;
    }
> {
    static readonly of = (item: Item, run: Item['run']) => {
        const shaped = ShapedText.of(item.face, run, item.settings);
        return new Measured({ ...item, run, shaped, base: bases(item, shaped), scales: new Map(), added: {}, amounts: { words: 0, letter: 0, glyph: 0 } });
    };

    reshaped(run: Item['run'], scales: ReadonlyMap<number, number> = this.scales, font: Font = this.face.font): Measured {
        const { text, glyphs, missing } = ShapedText.of({ font, em: this.face.em }, run, this.settings);
        const shaped = ShapedText.make({ text, glyphs: glyphs.map((glyph) => UndefinedOr.match(scales.get(glyph.cluster), { onUndefined: () => glyph, onDefined: (scale) => ({ ...rescaled(glyph, scale), xAdvance: glyph.xAdvance * scale }) })), missing });
        return new Measured({ ...this, run, scales, shaped, base: bases(this, shaped) });
    }
    featured(feature: Feature, limit: number) {
        const next = this.reshaped({ ...this.run, features: [...this.run.features, feature] });
        return Option.liftPredicate({ next, gain: next.shaped.advance - this.shaped.advance }, ({ gain }) => gain > 0 && gain <= limit);
    }
    addedWidth(mechanism: string) {
        return this.added[mechanism] ?? 0;
    }
    gained(mechanism: string, width: number) {
        return new Measured({ ...this, added: { ...this.added, [mechanism]: this.addedWidth(mechanism) + width } });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

const behaviorOf = <K extends keyof Behavior>(scriptFamily: Item['scriptFamily'], hook: K) => Option.flatMapNullishOr(scriptFamily, (family): Behavior[K] => behaviors[family][hook]);
const alternate = (settings: TextStyle) => Option.filter(Record.get(settings.features, Layout.justificationAlternates), Number.isGreaterThan(0));
const rescaled = (glyph: ShapedText['glyphs'][number], ratio: number): ShapedText['glyphs'][number] => ({ ...glyph, xOffset: glyph.xOffset * ratio, scale: glyph.scale * ratio, extents: Option.map(glyph.extents, (box) => ({ ...box, xBearing: box.xBearing * ratio, width: box.width * ratio })) });
const isWordSpace = (text: string, cluster: number) => WORD_SPACE.test(text.charAt(cluster));
const isLetter = (text: string, { class: kind, xAdvance, cluster }: ShapedText['glyphs'][number]) => kind !== 'MARK' && xAdvance !== 0 && !SPACE_SEPARATOR.test(text.charAt(cluster));
const bases = ({ face, scriptFamily }: Pick<Item, 'face' | 'scriptFamily'>, shaped: ShapedText) => {
    const wordSpace = 0x20;
    const { text } = shaped;
    const joins = behaviorOf(scriptFamily, 'joins');
    const joined = [...numerals(text), ...Option.match(joins, { onNone: Array.empty, onSome: (join) => words(text).flatMap((word) => join(text, word)) })];
    const joinAt = (cluster: number) => Array.findFirstIndex(joined, (join) => join.contains(cluster));
    const placed = Array.filterMap(shaped.glyphs, (each, at) => (isLetter(text, each) ? Result.succeed({ at, cluster: each.cluster, xAdvance: each.xAdvance }) : Result.failVoid));
    return {
        words: Math.sumPrecise(shaped.glyphs.filter(({ cluster }) => isWordSpace(text, cluster)).map(Struct.get('xAdvance'))),
        slots: new Set(Array.filterMap(Array.window(placed, 2), ([before, after]) => (Option.exists(joinAt(before.cluster), (join) => Option.contains(joinAt(after.cluster), join)) ? Result.failVoid : Result.succeed(before.at)))),
        space: Option.getOrElse(face.advance(wordSpace), () => 0),
        glyph: Math.sumPrecise(placed.map(Struct.get('xAdvance'))),
    };
};
const widths = ({ base, settings: { spacing }, amounts }: Measured) => ({
    words: base.words * spacing.word.desired + amounts.words,
    letter: base.slots.size * base.space * spacing.letter.desired + amounts.letter,
    glyph: base.glyph * spacing.glyph.desired + amounts.glyph,
});
const lineWidth = (line: Array.NonEmptyReadonlyArray<Measured>) =>
    Math.sumPrecise(
        line.map((measured) => {
            const { words: spaces, letter, glyph } = widths(measured);
            return measured.shaped.advance + spaces - measured.base.words + letter + glyph - measured.base.glyph;
        }),
    );
const prepared = (item: Item): Measured => {
    const { run, settings } = item;
    const justification = behaviorOf(item.scriptFamily, 'justification');
    const featured = { ...run, features: Option.isSome(alternate(settings)) ? [new Feature(Layout.justificationAlternates, 0), ...run.features] : run.features };
    const flagged = Option.match(justification, { onNone: () => featured, onSome: (family) => family.flagged(featured, settings) });
    const measured = Measured.of(item, ShapedText.converted(flagged, settings));
    return Option.match(justification, { onNone: () => measured, onSome: (family) => family.prepared(measured) });
};
const ranks = (line: Array.NonEmptyReadonlyArray<Measured>) =>
    Array.dedupe(
        line
            .flatMap((measured) => [...Record.values(Struct.omit(measured.settings.justification, ['words'])), ...Object.values(measured.settings.justification.words), ...Option.match(behaviorOf(measured.scriptFamily, 'justification'), { onNone: Array.empty, onSome: (family) => family.ranks(measured.settings) })])
            .toSorted(Order.Number),
    );

// --- [DISTRIBUTION]

const alternates = (measured: Measured, rank: number): readonly Omit<Mechanism, 'index'>[] =>
    alternate(measured.settings).pipe(
        Option.filter(() => measured.settings.justification.alternates === rank),
        Option.map((value) => new Feature(Layout.justificationAlternates, value)),
        Option.map((feature) => ({
            capacity: Option.match(measured.featured(feature, globalThis.Number.POSITIVE_INFINITY), { onNone: () => 0, onSome: Struct.get('gain') }),
            continuous: false,
            take: (current: Measured, amount: number) => Option.match(current.featured(feature, amount), { onNone: () => current, onSome: ({ next, gain }) => next.gained('alternates', gain) }),
        })),
        Option.toArray,
    );
const spacings = ({ base, settings, scriptFamily }: Measured, rank: number, stretching: boolean): readonly Omit<Mechanism, 'index'>[] => {
    const { spacing, justification: ranked } = settings;
    const sign = stretching ? 1 : -1;
    const wordRank = Option.getOrElse(
        Option.flatMapNullishOr(scriptFamily, (family) => ranked.words[family]),
        () => ranked.word,
    );
    return Record.collect({ words: { at: wordRank, range: spacing.word, width: base.words }, letter: { at: ranked.letter, range: spacing.letter, width: base.slots.size * base.space }, glyph: { at: ranked.glyph, range: spacing.glyph, width: base.glyph } }, (key, row) => ({ key, ...row }))
        .filter(({ at }) => at === rank)
        .map(({ key, range, width }) => ({ capacity: width * (stretching ? range.max - range.desired : range.desired - range.min), continuous: true, take: (current: Measured, amount: number) => new Measured({ ...current, amounts: { ...current.amounts, [key]: current.amounts[key] + sign * amount } }) }));
};
const mechanisms = (line: Array.NonEmptyReadonlyArray<Measured>, rank: number, stretching: boolean): readonly Mechanism[] =>
    line.flatMap((measured, index) =>
        [...spacings(measured, rank, stretching), ...(stretching ? [...alternates(measured, rank), ...Option.match(behaviorOf(measured.scriptFamily, 'justification'), { onNone: Array.empty, onSome: (family) => family.mechanisms(measured, rank) })] : [])].map((mechanism) => ({ ...mechanism, index })),
    );
const applied = (line: Array.NonEmptyReadonlyArray<Measured>, { index, take }: Mechanism, amount: number) => Array.map(line, (measured, at) => (at === index ? take(measured, amount) : measured));
const distribute = (line: Array.NonEmptyReadonlyArray<Measured>, rank: number, width: number) => {
    const slack = width - lineWidth(line);
    const group = mechanisms(line, rank, slack >= 0).filter((mechanism) => mechanism.capacity > 0);
    const total = Math.sumPrecise(group.map(Struct.get('capacity')));
    const target = Math.min(Math.abs(slack), total);
    const [continuous, discrete] = Array.partition(group, (mechanism) => (mechanism.continuous ? Result.succeed(mechanism) : Result.fail(mechanism)));
    const placed = discrete.reduce((current, mechanism) => applied(current, mechanism, (target * mechanism.capacity) / total), line);
    const rest = Math.max(0, target - Math.abs(lineWidth(placed) + slack - width));
    const shared = Math.sumPrecise(continuous.map(Struct.get('capacity')));
    return continuous.reduce((current, mechanism) => applied(current, mechanism, Math.min(mechanism.capacity, (rest * mechanism.capacity) / shared)), placed);
};

// --- [FINISHING]

const finish = (measured: Measured) => {
    const [original, spacing] = [measured.base, measured.settings.spacing];
    const { words: spaces, letter: letterWidth, glyph: glyphWidth } = widths(measured);
    const widening = Option.getOrElse(Number.divide(glyphWidth, original.glyph), () => spacing.glyph.desired);
    const wdth = Array.findFirst(measured.face.axes, ({ tag }) => widening !== 1 && tag === 'wdth');
    const set = Option.match(wdth, { onNone: () => measured, onSome: ({ value }) => measured.reshaped(measured.run, measured.scales, measured.face.instance({ wdth: value * widening })) });
    const { base } = set;
    const scale = Option.getOrElse(Number.divide(glyphWidth, base.glyph), () => 1);
    const wordRatio = Option.getOrElse(Number.divide(spaces, base.words), () => spacing.word.desired);
    const slot = Option.getOrElse(Number.divide(letterWidth, base.slots.size), () => 0);
    const { text } = set.shaped;
    const spaceRatio = (cluster: number) => (isWordSpace(text, cluster) ? wordRatio : 1);
    const [, glyphs] = Array.mapAccum(set.shaped.glyphs, { cluster: 0, addedAdvance: 0 }, (previous, each, at) => {
        const ratio = isLetter(text, each) ? scale : spaceRatio(each.cluster);
        const xAdvance = each.xAdvance * ratio + (base.slots.has(at) ? slot : 0);
        const scaled = rescaled(each, scale);
        return each.xAdvance === 0
            ? ([previous, { ...scaled, xOffset: scaled.xOffset - (each.cluster >= previous.cluster ? previous.addedAdvance : 0) }] as const)
            : ([
                  { cluster: each.cluster, addedAdvance: xAdvance - each.xAdvance * scale },
                  { ...scaled, xAdvance },
              ] as const);
    });
    return {
        shaped: ShapedText.make({ text, glyphs, missing: set.shaped.missing }),
        ratios: {
            word: Option.getOrElse(Number.divide(spaces, original.words), () => spacing.word.desired),
            letter: Option.getOrElse(Number.divide(slot, base.space), () => spacing.letter.desired),
            glyph: widening,
        },
        added: Record.union(measured.added, { word: spaces - original.words, letter: letterWidth, glyph: glyphWidth - original.glyph }, (_, measuredHere) => measuredHere),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { distribute, finish, type Item, type JustificationBehavior, lineWidth, MECHANISMS, Measured, prepared, ranks, SPACINGS, type Styled };
