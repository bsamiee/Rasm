import { Array, Data, Effect, Equal, Filter, flow, Function, Match, Number, Option, Order, Predicate, Record, Result, Stream, Struct } from 'effect';
import { EastAsianWidth, Script } from 'icu';
import { breakParagraph, breakRp, composeProtrusion, defaultBuildOptions, INF_PENALTY, ItemType, latinProtrusion, layoutLines, lineWidthAt, type ParagraphItems, type ProtrusionCodes, type ProtrusionTable, protrusionCodes, withSums } from 'justif/core';
import { Justification } from '#/composition/justification';
import { Line } from '#/composition/line';
import type { FontStack } from '#/font/stack';
import { Variations } from '#/font/variations';
import { OpticalKerning } from '#/kerning/optical';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { ParagraphStyle } from '#/style/paragraph';
import { BidiInfo } from '#/text/bidi';
import { Breaks } from '#/text/breaks';
import { TextDirection } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Widths = number | readonly number[] | ((line: number) => number);
type Shaping = Parameters<typeof Justification.measure>[0];
type Placed = { readonly span: Span; readonly source: number; readonly level: number };
type Overhang = { readonly start: number; readonly end: number };
type Styled = Data.TaggedEnum<{
    Text: { readonly span: Span; readonly style: CharacterStyle; readonly font: FontStack };
    Inline: { readonly span: Span; readonly width: number; readonly ascent: number; readonly descent: number; readonly overhang?: Overhang };
}>;
type Item = Data.TaggedEnum<{
    Text: Placed & { readonly shaping: Shaping };
    Initial: Placed & { readonly shaping: Shaping; readonly drop: number; readonly sink: number };
    Tab: Placed & { readonly shaping: Shaping };
    Inline: Placed & { readonly width: number; readonly ascent: number; readonly descent: number; readonly overhang: Overhang };
}>;
type Atom = { readonly item: ParagraphItems['items'][number]; readonly span: Span; readonly tab: Option.Option<Shaping>; readonly ascent: number; readonly descent: number };
type Break = Breaks['breaks'][number];
type List = {
    readonly atoms: Array.NonEmptyReadonlyArray<Atom>;
    readonly sums: ParagraphItems;
    readonly cumulative: Record<'width' | 'shrink' | 'expansion' | 'first' | 'last', readonly number[]>;
    readonly breaks: readonly { readonly at: number; readonly found: Break; readonly penalty: number }[];
};
type Measure = (line: number) => { readonly width: number; readonly indent: number };
type Reach = (start: number, at: number, line: number) => ReturnType<Measure> & { readonly natural: number; readonly shrink: number; readonly tabs: number };
type Walk = { readonly start: number; readonly last: Option.Option<number>; readonly breaks: readonly number[] };
type Fit = { readonly lines: ReturnType<typeof records>; readonly result: Parameters<typeof layoutLines>[1] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPACES = /(?<run>[ \t\n]+)/u;
const TABS = /\t/gu;
const DASH = /^\p{Pd}$/u;
const UNCOUNTED = /[\p{Mn}\p{P}]/u;
const JOINED = new Set([EastAsianWidth.Fullwidth, EastAsianWidth.Wide, EastAsianWidth.Halfwidth]);
const FLUSH: Overhang = { start: 0, end: 0 };
const RIGID = { type: ItemType.Box, run: 0, lp: 0, lpFirst: 0, rp: 0, hangStretch: 0, hangShrink: 0, expStretch: 0, expShrink: 0, trackStretch: 0, trackShrink: 0 } as const;
const GLUE = { type: ItemType.Glue, width: 0, stretch: 0, stretchFil: 0, shrink: 0, run: 0 } as const;
const FLAT = { tab: Option.none(), ascent: 0, descent: 0 } as const;
const UNTRIMMED: ReturnType<typeof Justification.measure>['edges'] = { start: Function.constant(0), end: { removed: 0, released: 0 } };
const UNBROKEN: Fit['result'] = { breakpoints: [], pass: 1, overfull: [], demerits: 0 };
const EDGES: Record<keyof ProtrusionCodes, { readonly edge: 'start' | 'end'; readonly glyph: <A>(glyphs: Array.NonEmptyReadonlyArray<A>) => A }> = { l: { edge: 'start', glyph: Array.headNonEmpty }, r: { edge: 'end', glyph: Array.lastNonEmpty } };
const WRAPS = { wrap: Function.identity, nowrap: Function.constant(INF_PENALTY) } as const satisfies Record<ParagraphStyle['whiteSpace']['wrap'], (penalty: number) => number>;
const ALIGNMENTS = {
    start: { fraction: 0, justified: false },
    center: { fraction: 0.5, justified: false },
    end: { fraction: 1, justified: false },
    justified: { fraction: 0, justified: true },
} as const satisfies Record<ReturnType<ParagraphStyle['lineAlignment']>, { readonly fraction: number; readonly justified: boolean }>;
const WHITE_SPACE = {
    collapse: {
        hangs: true,
        replace: (run, around) =>
            around.pipe(
                Option.filter(
                    (pair) =>
                        !run.includes('\n') ||
                        (!pair.includes('\u{200B}') &&
                            pair.some((character) => {
                                const point = character.codePointAt(0) ?? 0;
                                return !JOINED.has(EastAsianWidth.forChar(point)) || Script.forChar(point) === Script.Hangul;
                            })),
                ),
                Option.match({ onNone: () => '', onSome: () => ' ' }),
            ),
    },
    'preserve-breaks': { hangs: true, replace: (run, around) => (run.includes('\n') || Option.isNone(around) ? run.replaceAll(/[^\n]/gu, '') : ' ') },
    discard: { hangs: true, replace: () => '' },
    preserve: { hangs: true, replace: (run) => run },
    'preserve-spaces': { hangs: true, replace: (run) => ' '.repeat(run.length) },
    'break-spaces': { hangs: false, replace: (run) => run },
} as const satisfies Record<ParagraphStyle['whiteSpace']['collapse'], { readonly hangs: boolean; readonly replace: (run: string, around: Option.Option<readonly [string, string]>) => string }>;

// --- [MODELS] --------------------------------------------------------------------------

const Styled = Data.taggedEnum<Styled>();
const Item = Data.taggedEnum<Item>();

class Paragraph extends Data.Class<{
    readonly source: string;
    readonly text: string;
    readonly offset: (at: number) => number;
    readonly style: ParagraphStyle;
    readonly runs: Array.NonEmptyReadonlyArray<Styled>;
    readonly bidi: BidiInfo;
    readonly words: Words;
    readonly breaks: Breaks;
    readonly items: Array.NonEmptyReadonlyArray<Item>;
}> {
    static readonly Styled = Styled;
    static readonly Item = Item;
    static readonly of = Effect.fn('Paragraph.of')(function* (source: string, style: ParagraphStyle, runs: Array.NonEmptyReadonlyArray<Styled>) {
        const parts = source.split(SPACES);
        const spaced = tiled(
            parts.map((part, index) => {
                const text = index % 2 === 0 ? part : WHITE_SPACE[style.whiteSpace.collapse].replace(part, Option.all([Option.fromUndefinedOr([...(parts.at(index - 1) ?? '')].at(-1)), Option.fromUndefinedOr([...(parts.at(index + 1) ?? '')].at(0))]));
                return { source: part, text, offset: (unit: number) => Number.clamp(text.length - 1, { minimum: 0, maximum: unit }) };
            }),
        );
        const transformed = TextTransform.of(
            spaced.text,
            runs.filter(Styled.$is('Text')).map(({ span, style: character }) => ({ span: Span.make({ start: spaced.offset(span.start), end: spaced.offset(span.end) }), style: character })),
        );
        const shifted = flow(spaced.offset, transformed.offset);
        const digits = tiled(
            runs.map((run) => {
                const slice = transformed.text.slice(shifted(run.span.start), shifted(run.span.end));
                return Styled.$is('Text')(run) ? { source: slice, ...run.style.formatDigits(slice) } : { source: slice, text: slice, offset: Function.identity };
            }),
        );
        const offset = flow(shifted, digits.offset);
        const { text } = digits;
        const placed = Array.map(runs, (run) => {
            const span = Span.make({ start: offset(run.span.start), end: offset(run.span.end) });
            return Styled.$match(run, {
                Inline: ({ overhang = FLUSH, ...inline }) => ({ ...inline, span, overhang }),
                Text: (held) => ({ ...held, span, faces: Array.map(held.font.runs(text, held.style, span), ({ scale, ...face }) => ({ ...face, style: CharacterStyle.make({ ...held.style, size: held.style.size * scale, numberingSystem: Option.none() }) })) }),
            });
        });
        const styled = Array.filterMap(placed, Filter.tagged('Text'));
        const languages = styled.map(({ span, style: { language } }) => ({ span, language }));
        const bidi = BidiInfo.of(
            text,
            style.direction,
            Array.filterMap(styled, ({ span, style: { direction } }) => Result.fromOption(direction.pipe(Option.map((overriding) => ({ span, direction: overriding }))), Function.constVoid)),
        );
        const dictionaries = yield* Words.dictionaries(text);
        const words = Words.of(text, languages, dictionaries);
        const rows = yield* Array.match(styled.flatMap(Struct.get('faces')), {
            onEmpty: () => Effect.succeed([]),
            onNonEmpty: (held) =>
                OpticalKerning.make({})
                    .kerns(bidi, held, dictionaries)
                    .pipe(Stream.runCollect, Effect.map(Array.flatMap(Struct.get('rows')))),
        });
        const found = yield* Breaks.of(text, { lineBreak: style.lineBreak, hyphens: style.hyphens, dictionaries }, languages);
        const initial = Option.flatMap(style.initialLetter, (letter) => Option.map(Array.head(Span.graphemes(text)), (span) => ({ letter, span })));
        const cuts = Array.dedupe(
            Array.sort(
                [
                    ...bidi.runs(Span.of(text)).map(({ span }) => span.start),
                    ...text.matchAll(TABS).flatMap(({ index }) => [index, index + 1]),
                    ...initial.pipe(
                        Option.map(({ span }) => span.end),
                        Option.toArray,
                    ),
                ],
                Order.Number,
            ),
        );
        const levelAt = (at: number) => Option.getOrElse(Array.get(bidi.levels, at), () => TextDirection.level(bidi.base()));
        const limits = style.hyphenateLimitChars;
        return new Paragraph({
            source,
            text,
            offset,
            style,
            runs,
            bidi,
            words,
            breaks: new Breaks({
                text,
                breaks: found.breaks.filter((point) => {
                    const word = words.around(Span.make({ start: point.offset, end: point.offset }));
                    const sides = [
                        [limits.word, word],
                        [limits.before, Span.make({ start: word.start, end: point.offset })],
                        [limits.after, Span.make({ start: point.offset, end: word.end })],
                    ] as const;
                    return !Breaks.Break.$is('Hyphenation')(point) || sides.every(([limit, side]) => !Option.exists(limit, (least) => Array.fromIterable(side.slice(text)).filter((character) => !UNCOUNTED.test(character)).length < least));
                }),
            }),
            items: Array.flatMap(placed, (run, index): Array.NonEmptyReadonlyArray<Item> =>
                Match.valueTags(run, {
                    Inline: ({ span, width, ascent, descent, overhang }) => Array.of(Item.Inline({ span, source: index, level: levelAt(span.start), width, ascent, descent, overhang })),
                    Text: ({ faces }) =>
                        Array.flatMap(faces, ({ span, ...matched }) => {
                            const shaping = { ...matched, font: Variations.font(matched.face, matched.style, matched.synthesis), words };
                            return Array.flatMap(ScriptRun.of(text, span), (script) => {
                                const inner = cuts.filter((at) => script.span.start < at && at < script.span.end);
                                return Array.zipWith(Array.prepend(inner, script.span.start), Array.append(inner, script.span.end), (start, end) => {
                                    const cut = Span.make({ start, end });
                                    const fields = { source: index, span: cut, level: levelAt(cut.start), shaping: narrowed({ ...shaping, script, run: ShapedText.Run.make({ text, script: Option.some(script.code), kerns: rows }) }, cut, levelAt(cut.start)) };
                                    return initial.pipe(
                                        Option.filter(({ span: letter }) => Equal.equals(letter, cut)),
                                        Option.match({
                                            onNone: () => (cut.slice(text) === '\t' ? Item.Tab(fields) : Item.Text(fields)),
                                            onSome: ({ letter }) => {
                                                const { ascent, descent } = metrics(fields.shaping);
                                                const enlarged = CharacterStyle.make({ ...shaping.style, size: shaping.style.size + ((letter.size - 1) * (ascent + descent)) / matched.face.aspect('cap-height') });
                                                const sink = Option.getOrElse(letter.sink, () => Math.floor(letter.size));
                                                return Item.Initial({ ...fields, shaping: { ...fields.shaping, style: enlarged, font: Variations.font(matched.face, enlarged, matched.synthesis) }, drop: (sink - 1) * (ascent + descent), sink });
                                            },
                                        }),
                                    );
                                });
                            });
                        }),
                }),
            ),
        });
    });

    readonly #list = list(this, this.breaks.breaks);
    readonly #sources = Array.makeBy(this.source.length + 1, (at) => this.offset(at));
    readonly #initial = Option.map(Array.findFirst(this.items, Item.$is('Initial')), ({ shaping, sink }) => ({ width: ShapedText.of(shaping.font, shaping.run, shaping.style).advance(), sink }));

    compose(widths: Widths) {
        const measure = this.#measure(widths);
        const reach = extent(this.#list, measure, this.style.tabs);
        const { breaking } = this.style;
        const totalFit = ParagraphStyle.fields.breaking.schema.guards.TotalFit(breaking) && !this.#list.atoms.some(({ tab }) => Option.isSome(tab)) ? Option.some(breaking) : Option.none();
        return this.#set(
            this.#list,
            totalFit.pipe(
                Option.match({
                    onNone: (): Fit => ({ lines: records(firstFit(this.#list, reach), reach), result: UNBROKEN }),
                    onSome: (options): Fit => {
                        const final = this.#list.atoms.length - 1;
                        const result = breakParagraph(
                            this.#list.sums,
                            Array.makeBy(this.#list.breaks.length, (line) => measure(line).width),
                            options,
                        );
                        const breakpoints = Array.append(
                            result.breakpoints.filter((at) => at < final),
                            final,
                        );
                        return { lines: records(breakpoints, reach), result };
                    },
                }),
            ),
        );
    }
    lines(breaks: Array.NonEmptyReadonlyArray<number>, widths: Widths) {
        const given = new Set(breaks.map((at) => this.offset(at)));
        const held = Array.match(
            given
                .values()
                .filter((at) => !this.breaks.breaks.some(({ offset }) => offset === at))
                .toArray(),
            { onEmpty: () => this.#list, onNonEmpty: (added) => list(this, [...this.breaks.breaks, ...added.map((offset) => Breaks.Break.Opportunity({ offset }))]) },
        );
        const final = held.atoms.length - 1;
        const reach = extent(held, this.#measure(widths), this.style.tabs);
        const chosen = held.breaks.filter(({ at, found }) => at < final && (Breaks.Break.$is('Mandatory')(found) || given.has(found.offset))).map(Struct.get('at'));
        return this.#set(held, { lines: records(Array.append(chosen, final), reach), result: UNBROKEN });
    }
    measure(width: number) {
        const reach = extent(this.#list, this.#measure(width), this.style.tabs);
        const lines = records(firstFit(this.#list, reach), reach);
        return {
            lines: lines.length,
            width: widest(lines, this.style),
            height: Math.sumPrecise(
                lines.map(({ start, at }) => {
                    const { ascent, descent } = this.#list.atoms.slice(start, at + 1).reduce((held, atom) => ({ ascent: Math.max(held.ascent, atom.ascent), descent: Math.max(held.descent, atom.descent) }), { ascent: 0, descent: 0 });
                    return ascent + descent;
                }),
            ),
        };
    }
    #measure(widths: Widths): Measure {
        const { indent } = this.style;
        return (line) => {
            const start = indent.start + (line === 0 ? indent.first : 0) + Option.match(this.#initial, { onNone: () => 0, onSome: ({ width, sink }) => (line > 0 && line < sink ? width : 0) });
            return { width: (Predicate.isFunction(widths) ? widths(line) : lineWidthAt(widths, line)) - start - indent.end, indent: start };
        };
    }
    #set({ atoms, sums, cumulative }: List, { lines, result }: Fit) {
        const { text, style, bidi } = this;
        const natural = widest(lines, style);
        const fitted = Array.map(lines, (line) => (line.width === Infinity ? { ...line, width: natural - line.indent - style.indent.end } : line));
        const laid = layoutLines(
            sums,
            { ...result, breakpoints: fitted.map(Struct.get('at')) },
            fitted.map(({ width, tabs }) => width - tabs),
            { ...defaultBuildOptions, ...parameters(style) },
        );
        const desired = Record.map(style.spacing, Struct.get('desired'));
        const used = style.used();
        const forced = (at: number) => {
            const closing = Array.getUnsafe(atoms, at).item;
            return closing.type === ItemType.Penalty && closing.penalty <= -INF_PENALTY;
        };
        const spanOf = ({ start, end }: Span) =>
            Span.make(
                Record.map({ start, end }, (at) =>
                    Option.getOrElse(
                        Array.findFirstIndex(this.#sources, (mapped) => mapped >= at),
                        () => this.source.length,
                    ),
                ),
            );
        return Array.map(fitted, ({ at, width, indent }, index) => {
            const line = Array.getUnsafe(laid, index);
            const content = Span.make({ start: Array.getUnsafe(atoms, line.start).span.start, end: Array.getUnsafe(atoms, Array.getUnsafe(cumulative.last, at)).span.end });
            const levelled = Array.match(bidi.runs(content, content), {
                onEmpty: () => clip(this.items, content),
                onNonEmpty: Array.flatMap(({ span, level }) => Array.map(clip(this.items, span), (piece) => respan(piece, piece.span, level))),
            });
            const hyphen = line.hyphenated ? Array.findLastIndex(levelled, Item.$is('Text')) : Option.none();
            const pieces = Array.map(levelled, (piece, position): Item => (Option.contains(hyphen, position) && Item.$is('Text')(piece) ? { ...piece, shaping: signed(piece.shaping, piece.span) } : piece));
            const alignment = ALIGNMENTS[style.lineAlignment({ last: forced(at), single: this.words.within(content).length <= 1, direction: bidi.base() })];
            const previous = fitted[index - 1];
            const justified = Array.match(pieces.filter(Item.$is('Text')), {
                onEmpty: () => ({ runs: Array.empty<ReturnType<typeof Justification.justify>['runs'][number]>(), addedWidths: Struct.Record(Justification.Mechanism.literals, 0) }),
                onNonEmpty: (texts) =>
                    Justification.justify(Array.map(texts, Struct.get('shaping')), used, {
                        width: line.width + line.leftHang + line.rightHang - Math.sumPrecise(pieces.map(Item.$match({ Text: () => 0, Tab: () => 0, Inline: Struct.get('width'), Initial: ({ shaping }) => ShapedText.of(shaping.font, shaping.run, shaping.style).advance() }))),
                        justified: alignment.justified,
                        start: Item.$is('Text')(Array.headNonEmpty(pieces)) ? Option.some(previous === undefined || forced(previous.at)) : Option.none(),
                        end: Item.$is('Text')(Array.lastNonEmpty(pieces)),
                    }),
            });
            const [, drafted] = Array.mapAccum(pieces, 0, (taken, piece): readonly [number, typeof Line.Run.Type] =>
                Item.$match(piece, {
                    Text: ({ span, source, level }) => [taken + 1, Line.Run.cases.Shaped.make({ ...Array.getUnsafe(justified.runs, taken), level, source, span: spanOf(span) })] as const,
                    Initial: ({ span, source, level, shaping, drop }) => {
                        const shaped = ShapedText.of(shaping.font, shaping.run, shaping.style);
                        return [taken, Line.Run.cases.Shaped.make({ shaped: ShapedText.make({ ...shaped, glyphs: shaped.glyphs.map((glyph) => ({ ...glyph, yOffset: glyph.yOffset - drop })) }), face: shaping.face, font: shaping.font.font, ratios: desired, level, source, span: spanOf(span) })] as const;
                    },
                    Inline: ({ span, source, level, width: advance, ascent, descent }) => [taken, Line.Run.cases.Inline.make({ width: advance, ascent, descent, level, source, span: spanOf(span) })] as const,
                    Tab: ({ span, source, level, shaping }) => [taken, Line.Run.cases.Inline.make({ width: 0, ...metrics(shaping), level, source, span: spanOf(span) })] as const,
                }),
            );
            const hang = { start: line.leftHang, end: line.rightHang };
            const heights = Array.map(pieces, Item.$match({ Text: ({ shaping }) => metrics(shaping), Tab: ({ shaping }) => metrics(shaping), Inline: ({ ascent, descent }) => ({ ascent, descent }), Initial: () => ({ ascent: 0, descent: 0 }) }));
            const draft = Line.make({
                runs: drafted,
                direction: bidi.base(),
                offset: 0,
                slack: 0,
                ascent: Array.max(Array.map(heights, Struct.get('ascent')), Order.Number),
                descent: Array.max(Array.map(heights, Struct.get('descent')), Order.Number),
                ratio: Option.liftPredicate(line.ratio, globalThis.Number.isFinite),
                overflow: line.overflowPx,
                hyphenated: line.hyphenated,
                overfull: line.overfull,
                addedWidths: justified.addedWidths,
                hang,
            });
            const logical = Array.zip(
                pieces,
                Array.sortWith(draft.placed(), ({ run }) => draft.runs.indexOf(run), Order.Number),
            );
            const [pen, runs] = Array.mapAccum(logical, indent, (position, [piece, { run, left, right }], order) =>
                Option.match(Option.liftPredicate(piece, Item.$is('Tab')), {
                    onNone: () => [position + right - left, run] as const,
                    onSome: ({ span, source, level, shaping }) => {
                        const following = Array.takeWhile(logical.slice(order + 1), ([next]) => !Item.$is('Tab')(next)).map(([, placed]) => placed.run);
                        const { width: room, leader } = tabStop({ tabs: style.tabs, shaping, pen: position }, (character) => {
                            const limit = Option.flatMap(character, (sought) => Option.liftPredicate(text.indexOf(sought, span.end), Number.isGreaterThanOrEqualTo(0))).pipe(Option.getOrElse(() => Infinity));
                            return Math.sumPrecise(following.flatMap(Line.Run.match({ Shaped: ({ shaped }) => shaped.glyphs.filter(({ cluster }) => cluster < limit).map(Struct.get('xAdvance')), Inline: ({ width: advance }) => [advance] })));
                        });
                        const leaders = Option.match(leader, {
                            onNone: () => '',
                            onSome: (repeated) => {
                                const unit = ShapedText.of(shaping.font, ShapedText.Run.make({ text: repeated }), shaping.style).advance();
                                return unit > 0 ? repeated.repeat(Math.floor(room / unit)) : '';
                            },
                        });
                        const shaped = ShapedText.of(shaping.font, ShapedText.Run.make({ text: `${leaders} `, direction: Option.some('LTR') }), shaping.style);
                        const filled = ShapedText.make({ ...shaped, glyphs: shaped.glyphs.map((glyph, glyphAt) => (glyphAt === shaped.glyphs.length - 1 ? { ...glyph, xAdvance: glyph.xAdvance + room - shaped.advance() } : glyph)) });
                        return [position + room, Line.Run.cases.Shaped.make({ shaped: filled, face: shaping.face, font: shaping.font.font, ratios: desired, level, source, span: spanOf(span) })] as const;
                    },
                }),
            );
            const slack = width + hang.start + hang.end - (pen - indent);
            const [left] = TextDirection.toVisual(bidi.base(), { indent, hang: hang.start, fraction: alignment.fraction }, { indent: style.indent.end, hang: hang.end, fraction: 1 - alignment.fraction });
            return Line.make({ ...draft, runs, slack, offset: left.indent - left.hang + slack * left.fraction });
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const tiled = (pieces: readonly { readonly source: string; readonly text: string; readonly offset: (unit: number) => number }[]) => {
    const [end, offsets] = Array.mapAccum(pieces, 0, (target, { source, text, offset }) => [target + text.length, source.split('').map((_, unit) => target + offset(unit))] as const);
    const table = [...offsets.flat(), end];
    return { text: pieces.map(Struct.get('text')).join(''), offset: (at: number) => table[at] ?? end };
};
const narrowed = (shaping: Shaping, span: Span, level: number): Shaping => ({
    ...shaping,
    script: ScriptRun.make({ ...shaping.script, span }),
    run: { ...shaping.run, item: Option.some(span), direction: Option.some(TextDirection.ofLevel(level)), kerns: shaping.run.kerns.filter(({ index }) => span.contains(index - 1)) },
});
const signed = (shaping: Shaping, span: Span): Shaping => {
    const sign = shaping.face.covers('\u{2010}') ? '\u{2010}' : '-';
    const { text } = shaping.run;
    return { ...shaping, run: { ...shaping.run, text: `${text.slice(0, span.end)}${sign}${text.slice(span.end)}`, item: Option.some(Span.make({ start: span.start, end: span.end + sign.length })) } };
};
const close = ({ breaks }: Walk, at: number): Walk => ({ start: at + 1, last: Option.none(), breaks: [...breaks, at] });
const respan = (item: Item, span: Span, level: number): Item => (Item.$is('Inline')(item) ? { ...item, span, level } : { ...item, span, level, shaping: narrowed(item.shaping, span, level) });
const clip = (items: Array.NonEmptyReadonlyArray<Item>, span: Span) =>
    Array.map(
        Array.match(
            items.filter((item) => item.span.overlaps(span)),
            { onEmpty: () => Array.of(Array.findLast(items, (item) => item.span.start <= span.start).pipe(Option.getOrElse(() => Array.headNonEmpty(items)))), onNonEmpty: Function.identity },
        ),
        (item) => {
            const start = Math.max(item.span.start, span.start);
            return respan(item, Span.make({ start, end: Number.clamp(item.span.end, { minimum: start, maximum: span.end }) }), item.level);
        },
    );
const advanceOf = ({ face, font, style }: Pick<Shaping, 'face' | 'font' | 'style'>, codePoint: number) => Option.match(face.glyph(codePoint), { onNone: () => 0, onSome: (glyph) => font.em(font.font.glyphHAdvance(glyph)) * style.size });
const metrics = ({ font, style }: Pick<Shaping, 'font' | 'style'>) => {
    const extents = font.metrics.extents.horizontal;
    const ascent = extents.ascender * style.size;
    const descent = -extents.descender * style.size;
    const half = (style.lineHeight(extents, { ascent, descent }) - ascent - descent) / 2;
    return { ascent: ascent + half, descent: descent + half };
};
const parameters = (style: ParagraphStyle) => ParagraphStyle.fields.breaking.schema.match(style.breaking, { FirstFit: () => ParagraphStyle.fields.breaking.schema.cases.TotalFit.make({}), TotalFit: (fit) => fit });
const tabStop = ({ tabs, shaping, pen }: { readonly tabs: ParagraphStyle['tabs']; readonly shaping: Shaping; readonly pen: number }, after: (character: Option.Option<string>) => number) => {
    const threshold = advanceOf(shaping, 0x30) / 2;
    return Array.findFirst(tabs.stops, ({ position }) => position - pen >= threshold).pipe(
        Option.match({
            onNone: () => {
                const interval = Match.valueTags(tabs.size, { Spaces: ({ count }) => count * advanceOf(shaping, 0x20), Length: Struct.get('length') });
                return { width: interval > 0 ? Math.ceil((pen + threshold) / interval) * interval - pen : 0, leader: Option.none<string>() };
            },
            onSome: ({ position, alignment, leader }) => ({ width: Math.max(0, position - pen - Match.valueTags(alignment, { Start: () => 0, Center: () => after(Option.none()) / 2, End: () => after(Option.none()), Character: ({ character }) => after(Option.some(character)) })), leader }),
        }),
    );
};
const list = ({ text, style, items, bidi }: Paragraph, breaks: readonly Break[]): List => {
    const tex = parameters(style);
    const wrap = WRAPS[style.whiteSpace.wrap];
    const used = style.used();
    const measured = (shaping: Shaping) => Justification.measure(shaping, used).width;
    const tables = ParagraphStyle.fields.margins.schema.match(style.margins, { Flush: () => Option.none(), Optical: ({ hanging }) => Option.some(composeProtrusion(latinProtrusion, null, hanging)) });
    const credits = (shaping: Shaping) =>
        tables.pipe(
            Option.flatMap((held) => {
                const drawn = ShapedText.of(shaping.font, shaping.run, shaping.style);
                return Array.match(Array.sortWith(drawn.glyphs, Struct.get('cluster'), Order.Number), { onEmpty: Option.none, onNonEmpty: (glyphs) => Option.some({ ...held, glyphs, drawn }) });
            }),
            Option.match({
                onNone: () => ({ lp: 0, lpFirst: 0, rp: 0 }),
                onSome: ({ rest, first, glyphs, drawn }) => {
                    const credit = (code: keyof ProtrusionCodes, table: ProtrusionTable) => {
                        const glyph = EDGES[code].glyph(glyphs);
                        return Option.match(shaping.face.layout.opticalBound(shaping.font.font, glyph.glyph, TextDirection.toPhysical(bidi.base(), EDGES[code].edge)), {
                            onSome: (bound) => -bound * shaping.style.size,
                            onNone: () => ((protrusionCodes(table, String.fromCodePoint(drawn.text.codePointAt(glyph.cluster) ?? 0))?.[code] ?? 0) / 1000) * glyph.xAdvance,
                        });
                    };
                    return { lp: credit('l', rest), lpFirst: credit('l', first), rp: credit('r', rest) };
                },
            }),
        );
    const fill = ({ span, shaping }: Extract<Item, { readonly shaping: Shaping }>) => {
        const { width, capacity, edges } = Justification.measure(shaping, used);
        const flex = (side: 'stretch' | 'shrink') => Math.sumPrecise(Record.values(Struct.omit(capacity, ['glyph'])).map(Struct.get(side)));
        return { item: { ...RIGID, width, text: span.slice(text), ...credits(shaping), expStretch: capacity.glyph.stretch, expShrink: capacity.glyph.shrink, trackStretch: flex('stretch'), trackShrink: flex('shrink') }, edges };
    };
    const ordered = Array.dedupeWith(
        Array.sortWith(
            breaks.filter(({ offset }) => offset < text.length),
            Struct.get('offset'),
            Order.Number,
        ),
        (left: Break, right: Break) => left.offset === right.offset,
    );
    const [last, opened] = Array.mapAccum(ordered, 0, (start, found) => [found.offset, { span: Span.make({ start, end: found.offset }), found }] as const);
    const segments = Array.map(Array.append(opened, { span: Span.make({ start: last, end: text.length }), found: Breaks.Break.Mandatory({ offset: text.length }) }), ({ span, found }) => {
        const content = Span.make({ start: span.start, end: WHITE_SPACE[style.whiteSpace.collapse].hangs ? span.start + span.slice(text).trimEnd().length : span.end });
        return {
            span,
            found,
            content,
            boxes: Array.map(clip(items, content), (piece) =>
                Item.$match(piece, {
                    Text: (held) => ({ piece, ...fill(held), span: held.span, tab: Option.none(), ...metrics(held.shaping) }),
                    Initial: (held) => ({ ...FLAT, piece, item: fill(held).item, edges: UNTRIMMED, span: held.span }),
                    Tab: (held) => ({ piece, item: { ...RIGID, width: 0, text: held.span.slice(text) }, edges: UNTRIMMED, span: held.span, tab: Option.some(held.shaping), ...metrics(held.shaping) }),
                    Inline: (held) => ({ piece, item: { ...RIGID, width: held.width, text: held.span.slice(text), lp: -held.overhang.start, lpFirst: -held.overhang.start, rp: -held.overhang.end }, edges: UNTRIMMED, span: held.span, tab: Option.none(), ascent: held.ascent, descent: held.descent }),
                }),
            ),
        };
    });
    const [, laid] = Array.mapAccum(segments, 0, (count, { span, found, content, boxes }, index) => {
        const at = Span.make({ start: span.end, end: span.end });
        const ending = Array.lastNonEmpty(boxes);
        const joint =
            content.end === span.end
                ? Array.get(segments, index + 1).pipe(
                      Option.flatMap(({ boxes: next }) =>
                          Array.findFirst(items, (item: Item) => (item._tag === 'Text' && item.span.start < span.end && span.end < item.span.end ? Option.some(item) : Option.none())).pipe(
                              Option.map(({ shaping, level }) => {
                                  const opening = Array.headNonEmpty(next);
                                  return measured(narrowed(shaping, Span.make({ start: ending.span.start, end: opening.span.end }), level)) - ending.item.width - opening.item.width;
                              }),
                          ),
                      ),
                      Option.getOrElse(() => 0),
                  )
                : 0;
        const penalty = (fields: { readonly penalty: number; readonly width: number; readonly flagged: boolean; readonly hyphen: boolean; readonly rp: number }): Atom => ({ ...FLAT, item: { type: ItemType.Penalty, run: 0, ...fields, width: fields.width - ending.edges.end.removed }, span: at });
        const first = Option.match(Array.get(segments, index - 1), { onNone: () => true, onSome: (previous) => Breaks.Break.$is('Mandatory')(previous.found) });
        const opening = Array.headNonEmpty(boxes).edges.start(first);
        const trailing = (content.end < span.end ? clip(items, Span.make({ start: content.end, end: span.end })) : []).map((piece): Atom => ({
            ...FLAT,
            item: Option.match(Option.liftPredicate(piece, Item.$is('Text')), {
                onNone: () => GLUE,
                onSome: ({ shaping }) => {
                    const { width, capacity } = Justification.measure(shaping, used);
                    return { ...GLUE, width, ...capacity.word };
                },
            }),
            span: piece.span,
            tab: Option.map(Option.liftPredicate(piece, Item.$is('Tab')), Struct.get('shaping')),
        }));
        const closing = Breaks.Break.$match(found, {
            Mandatory: () => ({ before: [penalty({ penalty: INF_PENALTY, width: 0, flagged: false, hyphen: false, rp: 0 }), { ...FLAT, item: { ...GLUE, stretchFil: 1 }, span: at }], fields: { penalty: -INF_PENALTY, width: 0, flagged: false, hyphen: false, rp: 0 }, after: [] }),
            Opportunity: ({ offset }) => {
                const dash = DASH.test(text.charAt(offset - 1));
                return { before: [], fields: { penalty: wrap(dash ? tex.exHyphenPenalty : 0), width: -joint, flagged: dash, hyphen: false, rp: ending.item.rp }, after: trailing };
            },
            Hyphenation: ({ explicit }) => {
                const sign = Option.match(Option.liftPredicate(ending.piece, Item.$is('Text')), {
                    onNone: () => ({ width: 0, rp: 0 }),
                    onSome: ({ shaping, span: word }) => {
                        const hyphenated = signed(shaping, word);
                        return { width: measured(hyphenated) - ending.item.width, rp: credits(hyphenated).rp };
                    },
                });
                return { before: [], fields: { penalty: wrap(tex.hyphenPenalty), width: sign.width - joint, flagged: true, hyphen: !explicit, rp: sign.rp }, after: trailing };
            },
        });
        const set = Array.map(boxes, ({ piece: _, edges, ...box }, position): Atom => ({ ...box, item: { ...box.item, width: box.item.width + (position === boxes.length - 1 ? joint : 0) - (position === 0 ? opening : 0), hangShrink: position === boxes.length - 1 ? -edges.end.released : 0 } }));
        const glue = first || opening === 0 ? [] : [{ ...FLAT, item: { ...GLUE, width: opening }, span: Span.make({ start: span.start, end: span.start }) }];
        const atoms = Array.appendAll(Array.append([...glue, ...set, ...closing.before], penalty(closing.fields)), closing.after);
        return [count + atoms.length, { atoms, at: count + glue.length + boxes.length + closing.before.length, found, penalty: closing.fields.penalty }] as const;
    });
    const atoms = Array.flatMap(laid, Struct.get('atoms'));
    const sums = withSums(
        Array.map(atoms, Struct.get('item')),
        items.flatMap((item) => (Item.$is('Inline')(item) ? [] : [{ fontKey: item.shaping.face.name(), space: { width: advanceOf(item.shaping, 0x20), stretch: 0, shrink: 0 }, hyphenWidth: 0, ratioAtMax: 1, ratioAtMin: 1 }])),
    );
    return {
        atoms,
        sums,
        cumulative: Record.map({ width: sums.cumW, shrink: sums.cumZ, expansion: sums.cumExpZ, first: sums.firstBoxAfter, last: sums.lastBoxBefore }, (values: Iterable<number>) => Array.fromIterable(values)),
        breaks: laid.map(Struct.pick(['at', 'found', 'penalty'])),
    };
};
const extent =
    ({ atoms, sums, cumulative }: List, measure: Measure, tabs: ParagraphStyle['tabs']): Reach =>
    (start, at, line) => {
        const from = Array.getUnsafe(cumulative.first, start);
        const between = (values: readonly number[]) => Array.getUnsafe(values, at) - Array.getUnsafe(values, from);
        const measured = measure(line);
        const lp = Match.value(Array.getUnsafe(atoms, from).item).pipe(
            Match.when({ type: ItemType.Box }, (opening) => (line === 0 ? opening.lpFirst : opening.lp)),
            Match.orElse(() => 0),
        );
        const tabbed = atoms.slice(from, at).reduce((taken, { tab }, index) => Option.match(tab, { onNone: () => taken, onSome: (shaping) => taken + tabStop({ tabs, shaping, pen: measured.indent + Array.getUnsafe(cumulative.width, from + index) - Array.getUnsafe(cumulative.width, from) + taken }, () => 0).width }), 0);
        return {
            ...measured,
            natural: between(cumulative.width) + Array.getUnsafe(atoms, at).item.width + tabbed - lp - breakRp(sums.items, at),
            shrink: between(cumulative.shrink) + between(cumulative.expansion) - Option.match(Array.get(atoms, Array.getUnsafe(cumulative.last, at)), { onNone: () => 0, onSome: ({ item }) => (item.type === ItemType.Box ? item.hangShrink : 0) }),
            tabs: tabbed,
        };
    };
const firstFit = ({ atoms, breaks }: List, reach: Reach) => {
    const final = atoms.length - 1;
    const fits = (start: number, at: number, line: number) => {
        const { natural, shrink, width } = reach(start, at, line);
        return natural - shrink <= width;
    };
    const step = (walk: Walk, entry: List['breaks'][number]): Walk =>
        Match.value({ fitting: fits(walk.start, entry.at, walk.breaks.length), forced: entry.penalty <= -INF_PENALTY }).pipe(
            Match.when({ fitting: false }, () => Option.match(walk.last, { onNone: () => close(walk, entry.at), onSome: (previous) => step(close(walk, previous), entry) })),
            Match.when({ forced: true }, () => close(walk, entry.at)),
            Match.orElse(() => ({ ...walk, last: Option.some(entry.at) })),
        );
    const walked = breaks.filter(({ at, penalty }) => at < final && penalty < INF_PENALTY).reduce(step, { start: 0, last: Option.none(), breaks: [] });
    return Array.append(fits(walked.start, final, walked.breaks.length) ? walked.breaks : Option.match(walked.last, { onNone: () => walked.breaks, onSome: (previous) => close(walked, previous).breaks }), final);
};
const records = (breakpoints: Array.NonEmptyReadonlyArray<number>, reach: Reach) => Array.mapAccum(breakpoints, 0, (start, at, line) => [at + 1, { start, at, ...reach(start, at, line) }] as const)[1];
const widest = (lines: Array.NonEmptyReadonlyArray<{ readonly natural: number; readonly indent: number }>, { indent }: ParagraphStyle) =>
    Array.max(
        Array.map(lines, (line) => line.natural + line.indent),
        Order.Number,
    ) + indent.end;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paragraph };
