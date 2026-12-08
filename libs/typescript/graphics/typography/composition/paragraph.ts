import { Array, Data, Effect, Equal, flow, Function, Match, Number, Option, Order, Predicate, Record, Result, Stream, Struct } from 'effect';
import { EastAsianWidth, Script } from 'icu';
import { breakParagraph, composeProtrusion, defaultBuildOptions, INF_PENALTY, ItemType, latinProtrusion, layoutLines, lineWidthAt, type ParagraphItems, type ProtrusionCodes, type ProtrusionTable, protrusionCodes, withSums } from 'justif/core';
import { Justification } from '#/composition/justification';
import { Line } from '#/composition/line';
import type { Face } from '#/font/face';
import type { FontStack } from '#/font/stack';
import { Variations } from '#/font/variations';
import { OpticalKerning } from '#/kerning/optical';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { ParagraphStyle } from '#/style/paragraph';
import { BidiInfo } from '#/text/bidi';
import { Breaks } from '#/text/breaks';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Widths = number | readonly number[] | ((line: number) => number);
type Shaping = Parameters<typeof Justification.capacity>[0];
type Placed = { readonly span: Span; readonly source: number; readonly level: number };
type Styled = Data.TaggedEnum<{
    Text: { readonly span: Span; readonly style: CharacterStyle; readonly font: FontStack };
    Inline: { readonly span: Span; readonly width: number; readonly ascent: number; readonly descent: number };
}>;
type Item = Data.TaggedEnum<{
    Text: Placed & { readonly shaping: Shaping };
    Initial: Placed & { readonly shaping: Shaping; readonly drop: number; readonly sink: number };
    Tab: Placed & { readonly shaping: Shaping };
    Inline: Placed & { readonly width: number; readonly ascent: number; readonly descent: number };
}>;
type Atom = { readonly item: ParagraphItems['items'][number]; readonly span: Span; readonly tab: Option.Option<Shaping>; readonly ascent: number; readonly descent: number };
type List = { readonly atoms: Array.NonEmptyReadonlyArray<Atom>; readonly sums: ParagraphItems; readonly cumulative: Record<'width' | 'shrink' | 'expansion' | 'first' | 'last', readonly number[]>; readonly legal: readonly number[] };
type Measure = (line: number) => { readonly width: number; readonly start: number };
type Reach = (start: number, at: number, line: number) => { readonly natural: number; readonly shrink: number; readonly tabs: number; readonly width: number };
type Walk = { readonly start: number; readonly last: Option.Option<number>; readonly breaks: readonly number[] };
type Break = Breaks['breaks'][number];
type Fit = { readonly lines: Array.NonEmptyReadonlyArray<{ readonly start: number; readonly at: number; readonly tabs: number }>; readonly result: Parameters<typeof layoutLines>[1] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPACES = /(?<run>[ \t\n]+)/u;
const TABS = /\t/gu;
const DASH = /^\p{Pd}$/u;
const UNCOUNTED = /[\p{Mn}\p{P}]/u;
const JOINED = new Set([EastAsianWidth.Fullwidth, EastAsianWidth.Wide, EastAsianWidth.Halfwidth]);
const RIGID = { type: ItemType.Box, run: 0, lp: 0, lpFirst: 0, rp: 0, hangStretch: 0, hangShrink: 0, expStretch: 0, expShrink: 0, trackStretch: 0, trackShrink: 0 } as const;
const GLUE = { type: ItemType.Glue, width: 0, stretch: 0, stretchFil: 0, shrink: 0, run: 0 } as const;
const FLAT = { tab: Option.none(), ascent: 0, descent: 0 } as const;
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
                        !(
                            pair.includes('\u{200B}') ||
                            pair.every((character) => {
                                const point = character.codePointAt(0) ?? 0;
                                return JOINED.has(EastAsianWidth.forChar(point)) && Script.forChar(point) !== Script.Hangul;
                            })
                        ),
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
        const placed = Array.map(runs, (run) => ({ ...run, span: Span.make({ start: offset(run.span.start), end: offset(run.span.end) }) }));
        const styled = placed.filter(Styled.$is('Text'));
        const languages = styled.map(({ span, style: { language } }) => ({ span, language }));
        const bidi = BidiInfo.of(text, style.direction, Array.getSomes(styled.map(({ span, style: { direction } }) => Option.map(direction, (overriding) => ({ span, direction: overriding })))));
        const words = Words.of(text, languages);
        const faced = styled.flatMap((run) => run.font.runs(text, run.style, run.span).map((face) => ({ ...face, style: sized(run.style, face.scale) })));
        const rows = yield* Array.match(faced, {
            onEmpty: () => Effect.succeed([]),
            onNonEmpty: (held) =>
                OpticalKerning.make({})
                    .kerns(bidi, held)
                    .pipe(Stream.runCollect, Effect.map(Array.flatMap(Struct.get('rows')))),
        });
        const found = yield* Breaks.of(text, style, languages);
        const initial = Option.flatMap(style.initialLetter, (letter) => Option.map(Array.head(Span.graphemes(text)), (span) => ({ letter, span })));
        const cuts = Array.dedupe(
            Array.sort(
                [
                    ...changes(bidi.levels, 0),
                    ...text.matchAll(TABS).flatMap(({ index }) => [index, index + 1]),
                    ...initial.pipe(
                        Option.map(({ span }) => span.end),
                        Option.toArray,
                    ),
                ],
                Order.Number,
            ),
        );
        const levelAt = (at: number) => Option.getOrElse(Array.get(bidi.levels, at), () => bidi.baseLevel());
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
                Styled.$match(run, {
                    Inline: ({ span, width, ascent, descent }) => Array.of(Item.Inline({ span, source: index, level: levelAt(span.start), width, ascent, descent })),
                    Text: ({ span, style: character, font }) =>
                        Array.flatMap(font.runs(text, character, span), ({ span: face, ...matched }) => {
                            const shaping = { ...matched, style: sized(character, matched.scale), font: Variations.font(matched.face, sized(character, matched.scale), matched.synthesis), words };
                            return Array.flatMap(ScriptRun.of(text, face), (script) =>
                                Array.map(divide(script.span, cuts), (cut) => {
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
                                }),
                            );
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
        const final = this.#list.atoms.length - 1;
        const first = (): Fit => ({ lines: records(firstFit(this.#list, reach), reach), result: UNBROKEN });
        return this.#set(
            this.#list,
            ParagraphStyle.fields.breaking.schema.match(this.style.breaking, {
                FirstFit: first,
                TotalFit: (options): Fit => {
                    const result = breakParagraph(
                        this.#list.sums,
                        Array.makeBy(this.#list.legal.length, (line) => measure(line).width),
                        options,
                    );
                    return this.#list.atoms.some(({ tab }) => Option.isSome(tab))
                        ? first()
                        : {
                              lines: records(
                                  Array.append(
                                      result.breakpoints.filter((at) => at < final),
                                      final,
                                  ),
                                  reach,
                              ),
                              result,
                          };
                },
            }),
            measure,
        );
    }
    lines(breaks: Array.NonEmptyReadonlyArray<number>, widths: Widths) {
        const given = new Set(breaks.map((at) => this.offset(at)));
        const held = list(this, [...this.breaks.breaks, ...Array.fromIterable(given).map((at) => Breaks.Break.Opportunity({ offset: at }))]);
        const measure = this.#measure(widths);
        const final = held.atoms.length - 1;
        const chosen = Array.append(
            held.legal.filter((at) => at < final && given.has(Array.getUnsafe(held.atoms, at).span.start)),
            final,
        );
        return this.#set(held, { lines: records(chosen, extent(held, measure, this.style.tabs)), result: UNBROKEN }, measure);
    }
    measure(width: number) {
        const reach = extent(this.#list, this.#measure(width), this.style.tabs);
        const lines = records(firstFit(this.#list, reach), reach);
        return {
            lines: lines.length,
            width: Array.max(Array.map(lines, Struct.get('natural')), Order.Number),
            height: Math.sumPrecise(
                lines.map(({ start, at }) => {
                    const held = this.#list.atoms.slice(start, at + 1);
                    return Math.max(0, ...held.map(Struct.get('ascent'))) + Math.max(0, ...held.map(Struct.get('descent')));
                }),
            ),
        };
    }
    #measure(widths: Widths): Measure {
        const { indent } = this.style;
        return (line) => {
            const start = indent.start + (line === 0 ? indent.first : 0) + Option.match(this.#initial, { onNone: () => 0, onSome: ({ width, sink }) => (line > 0 && line < sink ? width : 0) });
            return { width: (Predicate.isFunction(widths) ? widths(line) : lineWidthAt(widths, line)) - start - indent.end, start };
        };
    }
    #set({ atoms, sums, cumulative }: List, { lines, result }: Fit, measure: Measure) {
        const { text, style, bidi } = this;
        const laid = layoutLines(
            sums,
            { ...result, breakpoints: lines.map(Struct.get('at')) },
            lines.map(({ tabs }, line) => measure(line).width - tabs),
            { ...defaultBuildOptions, ...parameters(style) },
        );
        const desired = Record.map(style.spacing, Struct.get('desired'));
        const spanOf = ({ start, end }: Span) =>
            Span.make(
                Record.map({ start, end }, (at) =>
                    Option.getOrElse(
                        Array.findFirstIndex(this.#sources, (mapped) => mapped >= at),
                        () => this.source.length,
                    ),
                ),
            );
        return Array.map(lines, ({ at }, index) => {
            const line = Array.getUnsafe(laid, index);
            const content = Span.make({ start: Array.getUnsafe(atoms, line.start).span.start, end: Array.getUnsafe(atoms, Array.getUnsafe(cumulative.last, at)).span.end });
            const levels = bidi.line(content);
            const levelled = Array.flatMap(clip(this.items, content), (piece) =>
                Array.map(divide(piece.span, changes(levels, content.start)), (span) =>
                    respan(
                        piece,
                        span,
                        Option.getOrElse(Array.get(levels, span.start - content.start), () => bidi.baseLevel()),
                    ),
                ),
            );
            const hyphen = Option.filter(Array.findLastIndex(levelled, Item.$is('Text')), () => line.hyphenated);
            const pieces = Array.map(levelled, (piece, position): Item =>
                Option.liftPredicate(piece, Item.$is('Text')).pipe(
                    Option.filter(() => Option.contains(hyphen, position)),
                    Option.match({
                        onNone: () => piece,
                        onSome: (ended) => {
                            const sign = hyphenOf(ended.shaping.face);
                            return { ...ended, shaping: { ...ended.shaping, run: { ...ended.shaping.run, text: `${text.slice(0, ended.span.end)}${sign}${text.slice(ended.span.end)}`, item: Option.some(Span.make({ start: ended.span.start, end: ended.span.end + sign.length })) } } };
                        },
                    }),
                ),
            );
            const alignment = ALIGNMENTS[style.lineAlignment({ last: Option.exists(penaltyOf(Array.getUnsafe(atoms, at).item), (penalty) => penalty <= -INF_PENALTY), single: this.words.within(content).length <= 1, direction: bidi.base() })];
            const justified = Array.match(pieces.filter(Item.$is('Text')), {
                onEmpty: () => ({ runs: Array.empty<ReturnType<typeof Justification.justify>['runs'][number]>(), addedWidths: Struct.Record(Justification.Mechanism.literals, 0) }),
                onNonEmpty: (texts) =>
                    Justification.justify(Array.map(texts, Struct.get('shaping')), style.used(), {
                        width: line.width + line.leftHang + line.rightHang - Math.sumPrecise(pieces.map(Item.$match({ Text: () => 0, Tab: () => 0, Inline: Struct.get('width'), Initial: ({ shaping }) => ShapedText.of(shaping.font, shaping.run, shaping.style).advance() }))),
                        justified: alignment.justified,
                    }),
            });
            const [, settled] = Array.mapAccum(pieces, 0, (taken, piece): readonly [number, Result.Result<typeof Line.Run.Type, Data.TaggedEnum.Value<Item, 'Tab'>>] =>
                Item.$match(piece, {
                    Text: ({ span, source, level }) => [taken + 1, Result.succeed(Line.Run.cases.Shaped.make({ ...Array.getUnsafe(justified.runs, taken), level, source, span: spanOf(span) }))] as const,
                    Initial: ({ span, source, level, shaping, drop }) => {
                        const shaped = ShapedText.of(shaping.font, shaping.run, shaping.style);
                        return [taken, Result.succeed(Line.Run.cases.Shaped.make({ shaped: ShapedText.make({ ...shaped, glyphs: shaped.glyphs.map((glyph) => ({ ...glyph, yOffset: glyph.yOffset - drop })) }), face: shaping.face, font: shaping.font.font, ratios: desired, level, source, span: spanOf(span) }))] as const;
                    },
                    Inline: ({ span, source, level, width, ascent, descent }) => [taken, Result.succeed(Line.Run.cases.Inline.make({ width, ascent, descent, level, source, span: spanOf(span) }))] as const,
                    Tab: (tab) => [taken, Result.fail(tab)] as const,
                }),
            );
            const { start, width } = measure(index);
            const [pen, runs] = Array.mapAccum(settled, start, (position, entry, order) =>
                Result.match(entry, {
                    onSuccess: (run) => [position + Line.Run.match(run, { Shaped: ({ shaped }) => shaped.advance(), Inline: Struct.get('width') }), run] as const,
                    onFailure: ({ span, source, level, shaping }) => {
                        const following = Array.getSuccesses(Array.takeWhile(settled.slice(order + 1), Result.isSuccess));
                        const { width: room, leader } = tabStop({ tabs: style.tabs, shaping, pen: position }, (character) => {
                            const limit = Option.match(character, { onNone: () => Infinity, onSome: (sought) => Number.clamp(text.indexOf(sought, span.end), { minimum: span.end, maximum: content.end }) });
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
            const hang = { start: line.leftHang, end: line.rightHang };
            const slack = width + hang.start + hang.end - (pen - start);
            const [left] = Direction.toVisual(bidi.base(), { indent: start, hang: hang.start, fraction: alignment.fraction }, { indent: style.indent.end, hang: hang.end, fraction: 1 - alignment.fraction });
            const heights = Array.map(pieces, Item.$match({ Text: ({ shaping }) => metrics(shaping), Tab: ({ shaping }) => metrics(shaping), Inline: ({ ascent, descent }) => ({ ascent, descent }), Initial: () => ({ ascent: 0, descent: 0 }) }));
            return Line.make({
                runs,
                direction: bidi.base(),
                offset: left.indent - left.hang + slack * left.fraction,
                slack,
                ascent: Array.max(Array.map(heights, Struct.get('ascent')), Order.Number),
                descent: Array.max(Array.map(heights, Struct.get('descent')), Order.Number),
                ratio: Option.liftPredicate(line.ratio, globalThis.Number.isFinite),
                overflow: line.overflowPx,
                hyphenated: line.hyphenated,
                overfull: line.overfull,
                addedWidths: justified.addedWidths,
                hang,
            });
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const tiled = (pieces: readonly { readonly source: string; readonly text: string; readonly offset: (unit: number) => number }[]) => {
    const [end, offsets] = Array.mapAccum(pieces, 0, (target, { source, text, offset }) => [target + text.length, source.split('').map((_, unit) => target + offset(unit))] as const);
    const table = [...offsets.flat(), end];
    return { text: pieces.map(Struct.get('text')).join(''), offset: (at: number) => table[at] ?? end };
};
const changes = (levels: readonly number[], origin: number) => Array.filterMap(Array.window(levels, 2), ([before, after], at) => (before === after ? Result.failVoid : Result.succeed(origin + at + 1)));
const divide = (span: Span, cuts: readonly number[]): Array.NonEmptyReadonlyArray<Span> => {
    const inner = cuts.filter((at) => span.start < at && at < span.end);
    return Array.zipWith(Array.prepend(inner, span.start), Array.append(inner, span.end), (start, end) => Span.make({ start, end }));
};
const narrowed = (shaping: Shaping, span: Span, level: number): Shaping => ({
    ...shaping,
    script: ScriptRun.make({ ...shaping.script, span }),
    run: { ...shaping.run, item: Option.some(span), direction: Option.some(Direction.ofLevel(level)), kerns: shaping.run.kerns.filter(({ index }) => span.contains(index - 1)) },
});
const hyphenOf = (face: Face) => (face.covers('\u{2010}') ? '\u{2010}' : '-');
const sized = (character: CharacterStyle, scale: number) => CharacterStyle.make({ ...character, size: character.size * scale, numberingSystem: Option.none() });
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
    const [ascent, descent] = [extents.ascender * style.size, -extents.descender * style.size];
    const half = (style.lineHeight(extents, { ascent, descent }) - ascent - descent) / 2;
    return { ascent: ascent + half, descent: descent + half };
};
const parameters = (style: ParagraphStyle) => ParagraphStyle.fields.breaking.schema.match(style.breaking, { FirstFit: () => ParagraphStyle.fields.breaking.schema.cases.TotalFit.make({}), TotalFit: (fit) => fit });
const penaltyOf = (item: Atom['item']) => (item.type === ItemType.Penalty ? Option.some(item.penalty) : Option.none());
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
    const used = style.used();
    const tables = ParagraphStyle.fields.margins.schema.match(style.margins, { Flush: () => Option.none(), Optical: ({ hanging }) => Option.some(composeProtrusion(latinProtrusion, null, hanging)) });
    const credits = (shaping: Shaping, shaped: () => ShapedText) =>
        tables.pipe(
            Option.flatMap((held) => {
                const drawn = shaped();
                return Array.match(Array.sortWith(drawn.glyphs, Struct.get('cluster'), Order.Number), { onEmpty: Option.none, onNonEmpty: (glyphs) => Option.some({ ...held, glyphs, drawn }) });
            }),
            Option.match({
                onNone: () => ({ lp: 0, lpFirst: 0, rp: 0 }),
                onSome: ({ rest, first, glyphs, drawn }) => {
                    const credit = (code: keyof ProtrusionCodes, table: ProtrusionTable) => {
                        const glyph = EDGES[code].glyph(glyphs);
                        return Option.match(shaping.face.layout.opticalBound(shaping.font.font, glyph.glyph, Direction.toPhysical(bidi.base(), EDGES[code].edge)), {
                            onSome: (bound) => -bound * shaping.style.size,
                            onNone: () => ((protrusionCodes(table, String.fromCodePoint(drawn.text.codePointAt(glyph.cluster) ?? 0))?.[code] ?? 0) / 1000) * glyph.xAdvance,
                        });
                    };
                    return { lp: credit('l', rest), lpFirst: credit('l', first), rp: credit('r', rest) };
                },
            }),
        );
    const fill = ({ span, shaping }: Extract<Item, { readonly shaping: Shaping }>) => {
        const capacity = Justification.capacity(shaping, used);
        const flex = (side: 'stretch' | 'shrink') => Math.sumPrecise(Record.values(Struct.omit(capacity, ['glyph'])).map(Struct.get(side)));
        return { ...RIGID, width: Justification.measureWidth([shaping], used), text: span.slice(text), ...credits(shaping, () => ShapedText.of(shaping.font, shaping.run, shaping.style)), expStretch: capacity.glyph.stretch, expShrink: capacity.glyph.shrink, trackStretch: flex('stretch'), trackShrink: flex('shrink') };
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
    const atoms = Array.flatMap(Array.append(opened, { span: Span.make({ start: last, end: text.length }), found: Breaks.Break.Mandatory({ offset: text.length }) }), ({ span, found }) => {
        const content = Span.make({ start: span.start, end: WHITE_SPACE[style.whiteSpace.collapse].hangs ? span.start + span.slice(text).trimEnd().length : span.end });
        const boxes = clip(items, content);
        const at = Span.make({ start: span.end, end: span.end });
        const penalty = (fields: { readonly penalty: number; readonly width: number; readonly flagged: boolean; readonly hyphen: boolean; readonly rp: number }, trailing: boolean): readonly Atom[] => [
            { ...FLAT, item: { type: ItemType.Penalty, run: 0, ...fields }, span: at },
            ...(trailing && content.end < span.end
                ? clip(items, Span.make({ start: content.end, end: span.end })).map((piece): Atom => {
                      const word = Item.$is('Text')(piece) ? Justification.capacity(piece.shaping, used).word : { stretch: 0, shrink: 0 };
                      return { ...FLAT, item: { ...GLUE, width: Item.$is('Text')(piece) ? Justification.measureWidth([piece.shaping], used) : 0, stretch: word.stretch, shrink: word.shrink }, span: piece.span, tab: Item.$is('Tab')(piece) ? Option.some(piece.shaping) : Option.none() };
                  })
                : []),
        ];
        return Array.appendAll(
            Array.map(
                boxes,
                Item.$match({
                    Text: (held): Atom => ({ item: fill(held), span: held.span, tab: Option.none(), ...metrics(held.shaping) }),
                    Initial: (held): Atom => ({ ...FLAT, item: fill(held), span: held.span }),
                    Tab: (held): Atom => ({ item: { ...RIGID, width: 0, text: held.span.slice(text) }, span: held.span, tab: Option.some(held.shaping), ...metrics(held.shaping) }),
                    Inline: (held): Atom => ({ item: { ...RIGID, width: held.width, text: held.span.slice(text) }, span: held.span, tab: Option.none(), ascent: held.ascent, descent: held.descent }),
                }),
            ),
            Breaks.Break.$match(found, {
                Mandatory: () => [{ ...FLAT, item: { ...GLUE, stretchFil: 1 }, span: at }, ...penalty({ penalty: -INF_PENALTY, width: 0, flagged: false, hyphen: false, rp: 0 }, false)],
                Opportunity: ({ offset }) => {
                    const dash = DASH.test(text.charAt(offset - 1));
                    return penalty({ penalty: WRAPS[style.whiteSpace.wrap](dash ? tex.exHyphenPenalty : 0), width: 0, flagged: dash, hyphen: false, rp: 0 }, true);
                },
                Hyphenation: ({ explicit }) => {
                    const sign = Option.match(Array.findLast(boxes, Item.$is('Text')), {
                        onNone: () => ({ width: 0, rp: 0 }),
                        onSome: ({ shaping }) => {
                            const shaped = ShapedText.of(shaping.font, ShapedText.Run.make({ text: hyphenOf(shaping.face) }), shaping.style);
                            return { width: shaped.advance(), rp: credits(shaping, () => shaped).rp };
                        },
                    });
                    return penalty({ penalty: WRAPS[style.whiteSpace.wrap](tex.hyphenPenalty), width: sign.width, flagged: true, hyphen: !explicit, rp: sign.rp }, true);
                },
            }),
        );
    });
    const sums = withSums(
        Array.map(atoms, Struct.get('item')),
        items.flatMap((item) => (Item.$is('Inline')(item) ? [] : [{ fontKey: item.shaping.face.name(), space: { width: advanceOf(item.shaping, 0x20), stretch: 0, shrink: 0 }, hyphenWidth: 0, ratioAtMax: 1, ratioAtMin: 1 }])),
    );
    return {
        atoms,
        sums,
        cumulative: Record.map({ width: sums.cumW, shrink: sums.cumZ, expansion: sums.cumExpZ, first: sums.firstBoxAfter, last: sums.lastBoxBefore }, (values: Iterable<number>) => Array.fromIterable(values)),
        legal: Array.filterMap(atoms, ({ item }, at) => (Option.exists(penaltyOf(item), (value) => value < INF_PENALTY) ? Result.succeed(at) : Result.failVoid)),
    };
};
const extent =
    ({ atoms, cumulative }: List, measure: Measure, tabs: ParagraphStyle['tabs']): Reach =>
    (start, at, line) => {
        const from = Array.getUnsafe(cumulative.first, start);
        const between = (values: readonly number[]) => Array.getUnsafe(values, at) - Array.getUnsafe(values, from);
        const { width, start: origin } = measure(line);
        const tabbed = atoms.slice(from, at).reduce((taken, { tab }, index) => Option.match(tab, { onNone: () => taken, onSome: (shaping) => taken + tabStop({ tabs, shaping, pen: origin + Array.getUnsafe(cumulative.width, from + index) - Array.getUnsafe(cumulative.width, from) + taken }, () => 0).width }), 0);
        return { natural: between(cumulative.width) + Array.getUnsafe(atoms, at).item.width + tabbed, shrink: between(cumulative.shrink) + between(cumulative.expansion), tabs: tabbed, width };
    };
const firstFit = ({ atoms, legal }: List, reach: Reach) => {
    const final = atoms.length - 1;
    const fits = (start: number, at: number, line: number) => {
        const { natural, shrink, width } = reach(start, at, line);
        return natural - shrink <= width;
    };
    const step = (walk: Walk, at: number): Walk =>
        Match.value({ fitting: fits(walk.start, at, walk.breaks.length), forced: Option.exists(penaltyOf(Array.getUnsafe(atoms, at).item), (penalty) => penalty <= -INF_PENALTY) }).pipe(
            Match.when({ fitting: false }, () => Option.match(walk.last, { onNone: () => close(walk, at), onSome: (previous) => step(close(walk, previous), at) })),
            Match.when({ forced: true }, () => close(walk, at)),
            Match.orElse(() => ({ ...walk, last: Option.some(at) })),
        );
    const walked = legal.filter((at) => at < final).reduce(step, { start: 0, last: Option.none(), breaks: [] });
    return Array.append(fits(walked.start, final, walked.breaks.length) ? walked.breaks : Option.match(walked.last, { onNone: () => walked.breaks, onSome: (previous) => close(walked, previous).breaks }), final);
};
const records = (breakpoints: Array.NonEmptyReadonlyArray<number>, reach: Reach) => Array.mapAccum(breakpoints, 0, (start, at, line) => [at + 1, { start, at, ...reach(start, at, line) }] as const)[1];

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paragraph };
