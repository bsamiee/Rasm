import { bisectLeft, bisector } from 'd3-array';
import { Array, Chunk, Data, Effect, Equal, flow, Function, Match, Number, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { type BreakResult, breakParagraph, breakRp, composeProtrusion, defaultBuildOptions, INF_PENALTY, ItemType, latinProtrusion, layoutLines, type LineWidths, lineWidthAt, type ParagraphItems, protrusionCodes, withSums } from 'justif/core';
import { Justification } from '#/composition/justification';
import { Line } from '#/composition/line';
import { Ruby } from '#/composition/ruby';
import { Spacing } from '#/composition/spacing';
import { TypesettingError } from '#/errors';
import type { FontInstance } from '#/font/instance';
import { FontLayout } from '#/font/layout';
import { FontStack } from '#/font/stack';
import { opticalKerning } from '#/kerning/optical-kerning';
import { CharacterStyle } from '#/style/character';
import { ParagraphStyle } from '#/style/paragraph';
import { BidiLevels } from '#/text/bidi-levels';
import { TextDirection } from '#/text/direction';
import { ScriptRun } from '#/text/script-run';
import { Segmentation } from '#/text/segmentation';
import { ShapedText } from '#/text/shaped-text';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';

// --- [VALUES] --------------------------------------------------------------------------

const ROUNDING = 2 ** -32;
const HUNG = 1000;
const VERTICAL = new Set<ParagraphStyle['writingMode']>(['vertical-rl', 'vertical-lr']);
const TABS = /\t/gv;
const DASH = /^\p{Pd}$/v;
const OBJECT = '\u{FFFC}';
const RIGID = { type: ItemType.Box, run: 0, lp: 0, lpFirst: 0, rp: 0, hangStretch: 0, hangShrink: 0, expStretch: 0, expShrink: 0, trackStretch: 0, trackShrink: 0 } as const;
const GLUE = { type: ItemType.Glue, width: 0, stretch: 0, stretchFil: 0, shrink: 0, run: 0 } as const;
const FLAT = { tab: undefined, ascent: 0, descent: 0 } as const;
const UNTRIMMED: ReturnType<typeof Justification.measure>['edges'] = { start: () => 0, end: { removed: 0, released: 0 } };
const FRACTIONS = { start: 0, center: 0.5, end: 1, justified: 0 } as const satisfies Record<ReturnType<ParagraphStyle['lineAlignment']>, number>;

// --- [TYPES] ---------------------------------------------------------------------------

type Widths = LineWidths | ((line: number) => number);
type Extent = Parameters<(typeof Line)['Run']['Inline']>[0]['box'];
type RubyLevel = Parameters<typeof Ruby.of>[1][number];
type Settings = { readonly families: FontStack['families']; readonly character?: Parameters<typeof CharacterStyle.of>[0]; readonly paragraph?: Parameters<typeof ParagraphStyle.of>[0] };
type Piece =
    | { readonly _tag: 'Text'; readonly text: string; readonly character?: (typeof CharacterStyle.Partial)['Encoded']; readonly families?: FontStack['families'] }
    | {
          readonly _tag: 'Ruby';
          readonly bases: Array.NonEmptyReadonlyArray<Content>;
          readonly levels: Array.NonEmptyReadonlyArray<Omit<RubyLevel, 'annotations'> & { readonly annotations: Array.NonEmptyReadonlyArray<Content>; readonly character?: (typeof CharacterStyle.Partial)['Encoded'] }>;
          readonly align?: RubyLevel['align'];
      }
    | ({ readonly _tag: 'Inline'; readonly text?: string } & Extent);
type Content = string | Array.NonEmptyReadonlyArray<string | Piece>;
type Placed = { readonly span: Span; readonly source: number; readonly level: number };
type Measure = (line: number) => { readonly width: number; readonly indent: number };
type Walk = { readonly start: number; readonly last: Option.Option<number>; readonly breaks: Chunk.Chunk<number> };
type Atom = { readonly item: ParagraphItems['items'][number]; readonly span: Span; readonly tab: ((pen: number) => number) | undefined; readonly ascent: number; readonly descent: number };
type Ending = (font: FontInstance) => string;
type Fitted = { readonly span: Span; readonly width: number; readonly indent: number; readonly forced: boolean; readonly ending: Ending | undefined; readonly line: ReturnType<typeof layoutLines>[number] };
type Break = Segmentation['breaks'][number];
type Item = Data.TaggedEnum<{ Text: Placed & { readonly shaped: ShapedText; readonly script: ScriptRun }; Initial: Placed & { readonly shaped: ShapedText; readonly drop: number; readonly sink: number }; Tab: Placed & { readonly shaped: ShapedText }; Inline: Placed & { readonly box: Extent } }>;

const Item = Data.taggedEnum<Item>();

class Paragraph extends Data.Class<{
    readonly source: string;
    readonly text: string;
    readonly offset: (index: number) => number;
    readonly sourceOffset: (index: number) => number;
    readonly style: ParagraphStyle;
    readonly bidi: BidiLevels;
    readonly segmentation: Segmentation;
    readonly spacing: Spacing;
    readonly kerning: Effect.Success<ReturnType<typeof opticalKerning>>;
    readonly items: Array.NonEmptyReadonlyArray<Item>;
}> {
    readonly #plan = compile(this, this.segmentation.breaks);
    readonly #initial = this.items.find(Item.$is('Initial'));
    readonly #used = this.style.used();

    static readonly of: (content: Content, settings: Settings) => Effect.Effect<Paragraph, TypesettingError | Schema.SchemaError> = Effect.fn('Paragraph.of')(function* (content: Content, { families, character: base, paragraph }: Settings) {
        const style = yield* ParagraphStyle.decode(paragraph);
        yield* VERTICAL.has(style.writingMode) ? TypesettingError.of({ _tag: 'Unsupported' }, `writing mode ${style.writingMode}`) : Effect.void;
        const outer = yield* CharacterStyle.decode(base);
        const stack = new FontStack({ families });
        const annotate = (character: CharacterStyle) => (annotation: Content) => Paragraph.of(annotation, { families, character });
        const listed: Array.NonEmptyReadonlyArray<string | Piece> = Predicate.isString(content) ? [content] : content;
        const parts = yield* Effect.forEach(listed, (piece): Effect.Effect<{ readonly text: string; readonly character: CharacterStyle; readonly stack: FontStack } | { readonly text: string; readonly box: (bidi: BidiLevels, index: number) => Extent }, TypesettingError | Schema.SchemaError> =>
            Match.valueTags(Predicate.isString(piece) ? { _tag: 'Text' as const, text: piece } : piece, {
                Text: ({ text, character, families: own }) => Effect.map(CharacterStyle.decode(character, outer), (decoded) => ({ text, character: decoded, stack: own === undefined ? stack : new FontStack({ families: own }) })),
                Inline: ({ text = OBJECT, ...box }) => Effect.as(decodeInline({ ...box, text }), { text, box: () => box }),
                Ruby: Effect.fnUntraced(function* ({ bases, levels, align }) {
                    const small = CharacterStyle.make({ ...outer, size: outer.size / 2 });
                    const annotated = yield* Effect.forEach(levels, ({ character, annotations, ...level }) => Effect.flatMap(CharacterStyle.decode(character, small), (decoded) => Effect.map(Effect.forEach(annotations, annotate(decoded)), (paragraphs) => ({ ...level, annotations: paragraphs }))));
                    const ruby = Ruby.of(yield* Effect.forEach(bases, annotate(outer)), annotated, align);
                    return { text: OBJECT, box: (bidi: BidiLevels, index: number) => ruby.inline(bidi, index) };
                }),
            }),
        );
        const runs = Span.tile(parts);
        const source = runs.map(Struct.get('text')).join('');
        const boxed = TextTransform.edit(runs.map((run) => ({ source: run.span, text: 'stack' in run ? run.text : OBJECT })));
        const collapsedText = TextTransform.collapse(boxed.text, style.whiteSpace.collapse);
        const collapsed = flow(boxed.offset, collapsedText.offset);
        const transformed = TextTransform.of(
            collapsedText.text,
            runs.flatMap((run) => ('stack' in run ? [{ span: Span.between(collapsed(run.span.start), collapsed(run.span.end)), style: run.character }] : [])),
        );
        const { text } = transformed;
        const offset = flow(collapsed, transformed.offset);
        const offsets = Array.makeBy(source.length + 1, offset);
        const sourceOffset = (index: number) => bisectLeft(offsets, index, 0, source.length);
        const placements = Array.map(runs, (run, index) => {
            const span = Span.between(offset(run.span.start), offset(run.span.end));
            return 'stack' in run ? { source: index, span, character: run.character, fonts: run.stack.runs(text, CharacterStyle.make({ ...run.character, transform: CharacterStyle.of().transform, numberingSystem: Option.none() }), span) } : { source: index, span, box: run.box };
        });
        const styled = placements.flatMap((run) => (run.fonts === undefined ? [] : [run]));
        const bidi = BidiLevels.of(text, { direction: Option.getOrUndefined(style.direction), overrides: styled.flatMap(({ span, character: { direction } }) => Option.toArray(direction).map((overriding) => ({ span, direction: overriding }))) });
        const segmentation = yield* Segmentation.of(text, { style, language: styled.map(({ span, character: { language } }) => ({ span, language: Option.getOrUndefined(language) })) });
        const kerning = yield* opticalKerning(bidi, segmentation, styled.flatMap(Struct.get('fonts')));
        const kerns = kerning.flatMap(Struct.get('rows'));
        const initial = Option.zipWith(style.initialLetter, Array.head(Span.graphemes(text)), (letter, span) => ({ ...letter, span }));
        const cuts = Array.dedupe(Array.sort([...bidi.runs(Span.of(text)).map(({ span }) => span.start), ...text.matchAll(TABS).flatMap(({ index }) => [index, index + 1]), ...Option.toArray(initial).map(({ span }) => span.end)], Order.Number));
        const elongates = ParagraphStyle.Kashida.isAnyOf(['Tatweel', 'Stretched'])(style.kashida);
        const shaping = (pieceIndex: number, font: FontInstance, script: ScriptRun): Item => {
            const { character, face } = font;
            const { span } = script;
            const level = bidi.levelAt(span.start);
            const options = {
                span,
                script: script.code,
                direction: TextDirection.ofLevel(level),
                features: (character.features[FontLayout.justificationAlternates] ?? 0) > 0 ? [{ tag: FontLayout.justificationAlternates, value: 0 }] : [],
                kerns: kerns.filter(({ index }) => span.contains(index - 1)),
                flags: elongates && script.spacing === 'cursive' ? (['PRODUCE_SAFE_TO_INSERT_TATWEEL'] as const) : [],
            };
            const shaped = font.shape(text, options);
            const own = { span, level, source: pieceIndex, shaped };
            return initial.pipe(
                Option.filter((letter) => Equal.equals(letter.span, span)),
                Option.match({
                    onNone: () => (span.slice(text) === '\t' ? Item.Tab(own) : Item.Text({ ...own, script })),
                    onSome: ({ size, sink: depth }) => {
                        const sink = Option.getOrElse(depth, () => Math.floor(size));
                        const { ascent, descent } = extents(shaped);
                        const enlarged = CharacterStyle.make({ ...character, size: character.size + ((size - 1) * (ascent + descent)) / face.aspect('cap-height') });
                        return Item.Initial({ ...own, shaped: face.at(enlarged, font.synthesis).shape(text, options), drop: (sink - 1) * (ascent + descent), sink });
                    },
                }),
            );
        };
        const items = Array.flatMap(placements, (run): Array.NonEmptyReadonlyArray<Item> =>
            run.fonts === undefined
                ? Array.of(Item.Inline({ source: run.source, span: run.span, level: bidi.levelAt(run.span.start), box: run.box(bidi, run.span.start) }))
                : Array.flatMap(run.fonts, ({ span, font }) =>
                      Array.flatMap(ScriptRun.of(text, span), (script) => {
                          const inner = cuts.filter((cut) => script.span.start < cut && cut < script.span.end);
                          return Array.zipWith(Array.prepend(inner, script.span.start), Array.append(inner, script.span.end), (start, end) => shaping(run.source, font, new ScriptRun({ ...script, span: Span.between(start, end) })));
                      }),
                  ),
        );
        const sourceKerning = kerning.map((run) => ({ ...run, span: Span.between(sourceOffset(run.span.start), sourceOffset(run.span.end)), rows: run.rows.map(({ index, length, ...row }) => ({ ...row, index: sourceOffset(index), length: sourceOffset(index + length) - sourceOffset(index) })) }));
        return new Paragraph({ source, text, offset, sourceOffset, style, bidi, segmentation, kerning: sourceKerning, spacing: new Spacing({ text, items: items.filter(Item.$is('Text')) }), items });
    });

    get missing(): readonly string[] {
        return Array.dedupe(this.items.flatMap((item) => (Item.$is('Inline')(item) ? [] : item.shaped.missing())));
    }
    measure(width: number) {
        return this.#plan.measure(this.#measure(width));
    }
    compose(widths: Widths = Infinity, { breaks, limit }: { readonly breaks?: Array.NonEmptyReadonlyArray<number>; readonly limit?: { readonly lines: number; readonly ellipsis?: string } } = {}): Array.NonEmptyReadonlyArray<Line> {
        const measure = this.#measure(widths);
        const lines = breaks === undefined ? this.#plan.fit(measure) : this.#broken(breaks, measure);
        const visible = limit === undefined || lines.length <= limit.lines ? lines : this.#clamped(lines, limit.lines, limit.ellipsis === undefined ? ellipsis : Function.constant(limit.ellipsis));
        return Array.map(visible, (line, index) => this.#set(line, visible[index - 1]?.forced ?? true));
    }
    #broken(breaks: readonly number[], measure: Measure) {
        const offsets = new Set(breaks.map((index) => this.offset(index)));
        const existing = new Set(this.segmentation.breaks.map(Struct.get('offset')));
        const added = Array.fromIterable(offsets.difference(existing)).map((offset) => Segmentation.Break.Opportunity({ offset }));
        return (added.length === 0 ? this.#plan : compile(this, [...this.segmentation.breaks, ...added])).layoutAt(offsets, measure);
    }
    #measure(widths: Widths): Measure {
        const { indent } = this.style;
        return (line) => {
            const sunk = this.#initial !== undefined && line > 0 && line < this.#initial.sink ? this.#initial.shaped.advance() : 0;
            const start = indent.start + (line === 0 ? indent.first : 0) + sunk;
            return { width: (Predicate.isFunction(widths) ? widths(line) : lineWidthAt(widths, line)) - start - indent.end, indent: start };
        };
    }
    #clamped(lines: Array.NonEmptyReadonlyArray<Fitted>, count: number, ending: Ending): Array.NonEmptyReadonlyArray<Fitted> {
        const { text, segmentation } = this;
        const last = Array.getUnsafe(lines, count - 1);
        const until = segmentation.breaks.find(({ _tag, offset }) => _tag === 'Mandatory' && offset >= last.span.end)?.offset ?? text.length;
        const ends = Array.prepend(Span.graphemes(text, Span.between(last.span.start, until)).map(Struct.get('end')), last.span.start);
        const cut = (index: number): Fitted => {
            const { start } = last.span;
            return { ...last, span: Span.between(start, start + text.slice(start, ends[index]).trimEnd().length), forced: true, ending, line: { ...last.line, hyphenated: false, overfull: false, overflowPx: 0, ratio: 0, rightHang: 0 } };
        };
        const overflows = bisector((index: number) => globalThis.Number(this.#set(cut(index), lines[count - 2]?.forced ?? true).slack < -ROUNDING * last.width));
        return Array.append(lines.slice(0, count - 1), cut(overflows.left(Array.makeBy(ends.length, Function.identity), 1, 1) - 1));
    }
    #set({ line, span: content, width, indent, forced, ending }: Fitted, opening: boolean) {
        const { style, bidi, segmentation, spacing, items } = this;
        const direction = bidi.base();
        const ratios = Record.map(style.spacing, Struct.get('desired'));
        const levelled = Array.match(bidi.runs(content, content), { onEmpty: () => clip(items, content), onNonEmpty: Array.flatMap(({ span, level }) => clip(items, span, level)) });
        const pieces = ending === undefined ? levelled : sealed(levelled, ending);
        const alignment = style.lineAlignment({ last: forced, single: segmentation.wordsIn(content).length <= 1, direction });
        const stretching = {
            spacing,
            width: line.width + line.leftHang + line.rightHang - Math.sumPrecise(pieces.map(Item.$match({ Text: () => 0, Tab: () => 0, Inline: ({ box }) => box.width, Initial: ({ shaped }) => shaped.advance() }))),
            justified: alignment === 'justified',
            start: Item.$is('Text')(Array.headNonEmpty(pieces)) ? Option.some(opening) : Option.none(),
            end: Item.$is('Text')(Array.lastNonEmpty(pieces)),
        };
        const { runs: stretched, addedWidths } = Array.match(pieces.filter(Item.$is('Text')), {
            onEmpty: () => ({ runs: [], addedWidths: Justification.unadded }),
            onNonEmpty: (texts) =>
                Justification.justify(
                    Array.map(texts, (item) => ({ ...item, words: segmentation })),
                    this.#used,
                    stretching,
                ),
        });
        const [, drafted] = Array.mapAccum(pieces, 0, (textIndex, piece) => {
            const place = { level: piece.level, source: piece.source, span: Span.between(this.sourceOffset(piece.span.start), this.sourceOffset(piece.span.end)) };
            const run: Line['runs'][number] = Item.$match(piece, {
                Text: () => Line.Run.Shaped({ ...place, ...Struct.pick(Array.getUnsafe(stretched, textIndex), ['shaped', 'ratios']) }),
                Initial: ({ shaped, drop }) => Line.Run.Shaped({ ...place, ratios, shaped: new ShapedText({ ...shaped, glyphs: shaped.glyphs.map((glyph) => ({ ...glyph, yOffset: glyph.yOffset - drop })) }) }),
                Inline: ({ box }) => Line.Run.Inline({ ...place, box }),
                Tab: ({ shaped }) => Line.Run.Inline({ ...place, box: { width: 0, ...extents(shaped) } }),
            });
            return [Item.$is('Text')(piece) ? textIndex + 1 : textIndex, { piece, place, run }] as const;
        });
        const [pen, runs] = Array.mapAccum(drafted, indent, (position, { piece, place, run }, order) => {
            const following = Array.takeWhile(drafted.slice(order + 1), (next) => !Item.$is('Tab')(next.piece)).map(Struct.get('run'));
            const resolvedRun = Item.$is('Tab')(piece) ? Line.Run.Shaped({ ...place, ratios, shaped: tabbed(piece, style.tabs, position, following) }) : run;
            return [position + Line.advance(resolvedRun), resolvedRun] as const;
        });
        const heights = Array.map(pieces, Item.$match({ Text: ({ shaped }) => extents(shaped), Tab: ({ shaped }) => extents(shaped), Inline: ({ box }) => box, Initial: () => FLAT }));
        const hang = { start: line.leftHang, end: line.rightHang };
        const slack = width + hang.start + hang.end - (pen - indent);
        const fraction = FRACTIONS[alignment];
        const [left] = TextDirection.toVisual(direction, indent - hang.start + slack * fraction, style.indent.end - hang.end + slack * (1 - fraction));
        return new Line({ paragraph: this, runs, direction, offset: left, slack, ...Line.tallest.combineAll(heights), ratio: Option.liftPredicate(line.ratio, globalThis.Number.isFinite), overflow: line.overflowPx, hyphenated: line.hyphenated, overfull: line.overfull, addedWidths, hang });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInline = Schema.decodeEffect(
    Schema.Struct({ width: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), ...Struct.Record(['ascent', 'descent'], Schema.Finite), text: Schema.NonEmptyString }).check(Schema.makeFilter(({ ascent, descent }) => ascent + descent >= 0, { expected: 'a box no shorter than nothing' })),
);
const LOCATED = Function.memoize((items: Array.NonEmptyReadonlyArray<Item>) => Span.locate(items));
const endingOf =
    (preferred: string, plain: string): Ending =>
    ({ face }) =>
        face.covers(preferred) ? preferred : plain;
const hyphen = endingOf('\u{2010}', '-');
const ellipsis = endingOf('…', '...');
const clip = (items: Array.NonEmptyReadonlyArray<Item>, span: Span, level?: number): Array.NonEmptyReadonlyArray<Item> => {
    const overlapping = Array.match(LOCATED(items).overlapping(span), { onEmpty: () => Array.of(items.findLast((item) => item.span.start <= span.start) ?? Array.headNonEmpty(items)), onNonEmpty: Function.identity });
    return Array.map(overlapping, (item): Item => {
        const start = Math.max(item.span.start, span.start);
        const cut = { span: Span.between(start, Number.clamp(item.span.end, { minimum: start, maximum: span.end })), level: level ?? item.level };
        const direction = TextDirection.ofLevel(cut.level);
        const sliced = (shaped: ShapedText) => (shaped.direction === direction ? shaped.slice(cut.span) : shaped.reshape({ span: cut.span, direction }));
        return Item.$match(item, { Inline: (inline) => ({ ...inline, ...cut }), Initial: (initial) => ({ ...initial, ...cut }), Tab: (tab) => ({ ...tab, ...cut }), Text: (text) => ({ ...text, ...cut, shaped: sliced(text.shaped) }) });
    });
};
const withEnding = (shaped: ShapedText, ending: Ending) => {
    const { text, span, font } = shaped;
    const inserted = ending(font);
    return shaped.reshape({ text: `${text.slice(0, span.end)}${inserted}${text.slice(span.end)}`, span: Span.between(span.start, span.end + inserted.length) });
};
const sealed = (pieces: Array.NonEmptyReadonlyArray<Item>, ending: Ending): Array.NonEmptyReadonlyArray<Item> => {
    const last = pieces.findLastIndex(Item.$is('Text'));
    return Array.map(pieces, (piece, index) => (index === last && Item.$is('Text')(piece) ? { ...piece, shaped: withEnding(piece.shaped, ending) } : piece));
};
const extents = ({ font: { metrics, character }, size }: ShapedText) => {
    const { horizontal } = metrics;
    const ascent = horizontal.ascender * size;
    const descent = -horizontal.descender * size;
    const half = (character.lineHeight(horizontal, { ascent, descent }) - ascent - descent) / 2;
    return { ascent: ascent + half, descent: descent + half };
};
const tabStop = ({ size, stops }: ParagraphStyle['tabs'], shaped: ShapedText, pen: number, after: (character?: string) => number) => {
    const threshold = shaped.font.advance(0x30) / 2;
    const interval = Match.valueTags(size, { Spaces: ({ count }) => count * shaped.font.advance(0x20), Length: ({ length }) => length });
    const stop = stops.find(({ position }) => position - pen >= threshold);
    return stop === undefined
        ? { width: interval > 0 ? Math.ceil((pen + threshold) / interval) * interval - pen : 0, leader: '' }
        : { width: Math.max(0, stop.position - pen - Match.valueTags(stop.alignment, { Start: () => 0, Center: () => after() / 2, End: () => after(), Character: ({ character }) => after(character) })), leader: Option.getOrElse(stop.leader, () => '') };
};
const tabbed = ({ shaped, span }: Extract<Item, { readonly _tag: 'Tab' }>, tabs: ParagraphStyle['tabs'], pen: number, following: readonly Parameters<typeof Line.advance>[0][]) => {
    const { width, leader } = tabStop(tabs, shaped, pen, (character) => {
        const position = character === undefined ? -1 : shaped.text.indexOf(character, span.end);
        const limit = position < 0 ? Infinity : position;
        return Math.sumPrecise(following.flatMap(Line.Run.$match({ Shaped: (run) => run.shaped.glyphs.flatMap(({ cluster, xAdvance }) => (cluster < limit ? [xAdvance] : [])), Inline: ({ box }) => [box.width] })));
    });
    const unit = leader === '' ? 0 : shaped.font.shape(leader).advance();
    const shapedLeader = shaped.font.shape(`${unit > 0 ? leader.repeat(Math.floor(width / unit)) : ''} `, { direction: 'LTR' });
    const rest = width - shapedLeader.advance();
    return new ShapedText({ ...shaped, glyphs: shapedLeader.glyphs.map((glyph, index) => ({ ...glyph, cluster: span.start, xAdvance: glyph.xAdvance + (index === shapedLeader.glyphs.length - 1 ? rest : 0) })) });
};
const compile = ({ text, style, items, bidi, segmentation, spacing }: Pick<Paragraph, 'text' | 'style' | 'items' | 'bidi' | 'segmentation' | 'spacing'>, points: Segmentation['breaks']) => {
    const tex = ParagraphStyle.Breaking.guards.TotalFit(style.breaking) ? style.breaking : ParagraphStyle.Breaking.cases.TotalFit.make({});
    const direction = bidi.base();
    const used = style.used();
    const hangs = style.whiteSpace.collapse !== 'break-spaces';
    const wrap = (penalty: number) => (style.whiteSpace.wrap === 'nowrap' ? INF_PENALTY : penalty);
    const tabWidth = (shaped: ShapedText) => (pen: number) => tabStop(style.tabs, shaped, pen, () => 0).width;
    const measured = (item: Extract<Item, { readonly _tag: 'Text' }>) => Justification.measure({ ...item, words: segmentation }, used, spacing);
    const table = ParagraphStyle.MarginAlignment.match(style.marginAlignment, { Flush: () => undefined, Optical: ({ hangingPunctuation }) => composeProtrusion(latinProtrusion, null, hangingPunctuation) });
    const protrusions = (shaped: ShapedText) => {
        const past = (code: 'l' | 'r', codes: Parameters<typeof protrusionCodes>[0], index: number) => {
            const cluster = shaped.clusters().at(index);
            const glyph = cluster?.glyphs.find((candidate) => candidate.class !== 'MARK') ?? cluster?.glyphs[0];
            const opticalBound = Option.flatMap(Option.fromUndefinedOr(glyph), (base) => shaped.font.opticalBound(base.glyph, TextDirection.toPhysical(direction, code === 'l' ? 'start' : 'end')));
            const listed = protrusionCodes(codes, String.fromCodePoint(shaped.text.codePointAt(glyph?.cluster ?? 0) ?? 0))?.[code] ?? 0;
            return Option.match(opticalBound, { onSome: (bound) => ({ hung: false, distance: -bound * shaped.size }), onNone: () => ({ hung: listed === HUNG, distance: (listed / HUNG) * (glyph?.xAdvance ?? 0) }) });
        };
        const opening = (codes: Parameters<typeof protrusionCodes>[0]) => {
            const { hung, distance } = past('l', codes, 0);
            return distance + (hung ? past('l', table?.credit ?? {}, 1).distance : 0);
        };
        return table === undefined || shaped.glyphs.length === 0 ? { lp: 0, lpFirst: 0, rp: 0 } : { lp: opening(table.rest), lpFirst: opening(table.first), rp: past('r', table.rest, -1).distance };
    };
    const measureText = (item: Extract<Item, { readonly _tag: 'Text' }>) => {
        const { width, capacity, edges } = measured(item);
        const flex = (side: 'stretch' | 'shrink') => Number.sumAll(Record.values(Struct.omit(capacity[side], ['glyph'])));
        return { box: { ...RIGID, width, text: item.span.slice(text), ...protrusions(item.shaped), expStretch: capacity.stretch.glyph, expShrink: capacity.shrink.glyph, trackStretch: flex('stretch'), trackShrink: flex('shrink') }, edges, tab: undefined, ...extents(item.shaped) };
    };
    const boxed = (piece: Item) => ({
        piece,
        span: piece.span,
        ...Item.$match(piece, {
            Text: measureText,
            Initial: ({ shaped, span }) => ({ ...FLAT, box: { ...RIGID, width: shaped.advance(), text: span.slice(text), ...protrusions(shaped) }, edges: UNTRIMMED }),
            Tab: ({ shaped, span }) => ({ box: { ...RIGID, width: 0, text: span.slice(text) }, edges: UNTRIMMED, tab: tabWidth(shaped), ...extents(shaped) }),
            Inline: ({ box: { width, ascent, descent, overhang = { start: 0, end: 0 } }, span }) => ({ box: { ...RIGID, width, text: span.slice(text), lp: -overhang.start, lpFirst: -overhang.start, rp: -overhang.end }, edges: UNTRIMMED, tab: undefined, ascent, descent }),
        }),
    });
    const ordered = Array.dedupeWith(
        Array.sortWith(
            points.filter(({ offset }) => offset < text.length),
            Struct.get('offset'),
            Order.Number,
        ),
        (left: Break, right: Break) => left.offset === right.offset,
    );
    const [, segments] = Array.mapAccum(Array.append(ordered, Segmentation.Break.Mandatory({ offset: text.length })), 0, (start, segmentBreak) => {
        const span = Span.between(start, segmentBreak.offset);
        const content = hangs ? Span.between(start, start + span.slice(text).trimEnd().length) : span;
        return [segmentBreak.offset, { span, segmentBreak, content, boxes: Array.map(clip(items, content), boxed) }] as const;
    });
    const joints = Array.map(segments, ({ span, content, boxes }, index) => {
        const next = segments[index + 1];
        const item = content.end === span.end && next !== undefined ? Option.getOrUndefined(LOCATED(items).at(span.end)) : undefined;
        const { piece } = Array.lastNonEmpty(boxes);
        const inside = item !== undefined && Item.$is('Text')(item) && item.span.start < span.end && (!spacing.plain || style.spacing.letter.desired !== 0 || item.shaped.isUnsafeToBreak(span.end));
        const opening = next?.boxes[0];
        return inside && opening !== undefined ? Array.headNonEmpty(clip([item], Span.between(piece.span.start, opening.span.end))) : undefined;
    }).map((jointItem, index) => (jointItem !== undefined && Item.$is('Text')(jointItem) ? measured(jointItem).width - (segments[index]?.boxes.at(-1)?.box.width ?? 0) - (segments[index + 1]?.boxes[0].box.width ?? 0) : 0));
    const [, laid] = Array.mapAccum(segments, 0, (count, { span, segmentBreak, content, boxes }, index) => {
        const joint = joints[index] ?? 0;
        const ending = Array.lastNonEmpty(boxes);
        const endSpan = Span.between(span.end, span.end);
        const penalty = (fields: { readonly penalty: number; readonly width: number; readonly flagged: boolean; readonly hyphen: boolean; readonly rp: number }): Atom => ({ ...FLAT, item: { type: ItemType.Penalty, run: 0, ...fields, width: fields.width - ending.edges.end.removed }, span: endSpan });
        const first = index === 0 || segments[index - 1]?.segmentBreak._tag === 'Mandatory';
        const opening = Array.headNonEmpty(boxes).edges.start(first);
        const trailing = () =>
            (content.end < span.end ? clip(items, Span.between(content.end, span.end)) : []).map((piece): Atom => {
                const { width, capacity } = Item.$is('Text')(piece) ? measured(piece) : { width: 0, capacity: { stretch: { word: 0 }, shrink: { word: 0 } } };
                return { ...FLAT, item: { ...GLUE, width, stretch: capacity.stretch.word, shrink: capacity.shrink.word }, span: piece.span, tab: Item.$is('Tab')(piece) ? tabWidth(piece.shaped) : undefined };
            });
        const closing = Segmentation.Break.$match(segmentBreak, {
            Mandatory: () => ({ before: [penalty({ penalty: INF_PENALTY, width: 0, flagged: false, hyphen: false, rp: 0 }), { ...FLAT, item: { ...GLUE, stretchFil: 1 }, span: endSpan }], fields: { penalty: -INF_PENALTY, width: 0, flagged: false, hyphen: false, rp: 0 }, after: [] }),
            Opportunity: ({ offset }) => {
                const dash = DASH.test(text.charAt(offset - 1));
                return { before: [], fields: { penalty: wrap(dash ? tex.exHyphenPenalty : 0), width: -joint, flagged: dash, hyphen: false, rp: ending.box.rp }, after: trailing() };
            },
            Hyphenation: ({ explicit }) => {
                const { piece, box } = ending;
                const hyphenated = Item.$is('Text')(piece) ? { ...piece, shaped: withEnding(piece.shaped, hyphen) } : undefined;
                const hyphenation = hyphenated === undefined ? { width: 0, rp: 0 } : { width: measured(hyphenated).width - box.width, rp: protrusions(hyphenated.shaped).rp };
                return { before: [], fields: { penalty: wrap(tex.hyphenPenalty), width: hyphenation.width - joint, flagged: true, hyphen: !explicit, rp: hyphenation.rp }, after: trailing() };
            },
        });
        const set = Array.map(boxes, ({ box, edges, span: boxSpan, tab, ascent, descent }, position): Atom => {
            const last = position === boxes.length - 1;
            return { span: boxSpan, tab, ascent, descent, item: { ...box, width: box.width + (last ? joint : 0) - (position === 0 ? opening : 0), hangShrink: last ? -edges.end.released : 0 } };
        });
        const glue = first || opening === 0 ? [] : [{ ...FLAT, item: { ...GLUE, width: opening }, span: Span.between(span.start, span.start) }];
        const atoms = Array.appendAll(Array.append([...glue, ...set, ...closing.before], penalty(closing.fields)), closing.after);
        return [count + atoms.length, { atoms, atomIndex: count + glue.length + boxes.length + closing.before.length, segmentBreak, penalty: closing.fields.penalty }] as const;
    });
    const atoms = Array.flatMap(laid, Struct.get('atoms'));
    const reference = items.find((item) => !Item.$is('Inline')(item));
    const space = reference === undefined || Item.$is('Inline')(reference) ? 0 : reference.shaped.font.advance(0x20);
    const sums = withSums(Array.map(atoms, Struct.get('item')), [{ fontKey: '', space: { width: space, stretch: 0, shrink: 0 }, hyphenWidth: 0, ratioAtMax: 1, ratioAtMin: 1 }]);
    const { firstBoxAfter, lastBoxBefore, cumW, cumZ, cumExpZ } = sums;
    const final = atoms.length - 1;
    const hasTabs = atoms.some(({ tab }) => tab !== undefined);
    const extent = (measure: Measure, start: number, atomIndex: number, line: number) => {
        const from = firstBoxAfter[start] ?? 0;
        const between = (values: ArrayLike<number>) => (values[atomIndex] ?? 0) - (values[from] ?? 0);
        const { width, indent } = measure(line);
        const leading = Array.getUnsafe(atoms, from).item;
        const hanging = leading.type === ItemType.Box ? leading[line === 0 ? 'lpFirst' : 'lp'] : 0;
        const tabs = hasTabs ? atoms.slice(from, atomIndex).reduce((tabWidths, { tab }, index) => tabWidths + (tab?.(indent + (cumW[from + index] ?? 0) - (cumW[from] ?? 0) + tabWidths) ?? 0), 0) : 0;
        const ending = atoms[lastBoxBefore[atomIndex] ?? 0]?.item;
        const released = ending?.type === ItemType.Box ? ending.hangShrink : 0;
        return { start, atomIndex, width, indent, tabs, natural: between(cumW) + Array.getUnsafe(atoms, atomIndex).item.width + tabs - hanging - breakRp(sums.items, atomIndex), shrink: between(cumZ) + between(cumExpZ) - released };
    };
    const firstFit = (measure: Measure) => {
        const fits = (walk: Walk, atomIndex: number) => {
            const { natural, shrink, width } = extent(measure, walk.start, atomIndex, Chunk.size(walk.breaks));
            return natural - shrink <= width;
        };
        const close = (walk: Walk, atomIndex: number): Walk => ({ start: atomIndex + 1, last: Option.none(), breaks: Chunk.append(walk.breaks, atomIndex) });
        const step = (walk: Walk, entry: (typeof laid)[number]): Walk => {
            const open = entry.penalty <= -INF_PENALTY ? close(walk, entry.atomIndex) : { ...walk, last: Option.some(entry.atomIndex) };
            return fits(walk, entry.atomIndex) ? open : Option.match(walk.last, { onNone: () => close(walk, entry.atomIndex), onSome: (previous) => step(close(walk, previous), entry) });
        };
        const walked = laid.filter(({ atomIndex, penalty }) => atomIndex < final && penalty < INF_PENALTY).reduce(step, { start: 0, last: Option.none(), breaks: Chunk.empty<number>() });
        const reached = fits(walked, final) ? Option.none() : walked.last;
        return [...walked.breaks, ...Option.toArray(reached)];
    };
    const linesAt = (breakpoints: readonly number[], measure: Measure) =>
        Array.mapAccum(
            Array.append(
                breakpoints.filter((atomIndex) => atomIndex < final),
                final,
            ),
            0,
            (start, atomIndex, line) => [atomIndex + 1, extent(measure, start, atomIndex, line)] as const,
        )[1];
    const widest = (lines: ReturnType<typeof linesAt>) => Number.ReducerMax.combineAll(lines.map(({ natural, indent }) => natural + indent)) + style.indent.end;
    const unbroken = (breakpoints: number[]): BreakResult => ({ breakpoints, pass: 1, overfull: [], demerits: 0 });
    const layout = (result: BreakResult, measure: Measure) => {
        const lines = linesAt(result.breakpoints, measure);
        const natural = widest(lines);
        const measuredLines = Array.map(lines, (line) => (line.width === Infinity ? { ...line, width: natural - line.indent - style.indent.end } : line));
        const linesLaid = layoutLines(
            sums,
            { ...result, breakpoints: measuredLines.map(Struct.get('atomIndex')) },
            measuredLines.map(({ width, tabs }) => width - tabs),
            { ...defaultBuildOptions, ...tex },
        );
        return Array.map(measuredLines, ({ atomIndex, width, indent }, index): Fitted => {
            const line = Array.getUnsafe(linesLaid, index);
            const { item } = Array.getUnsafe(atoms, atomIndex);
            const span = Span.between(Array.getUnsafe(atoms, line.start).span.start, Array.getUnsafe(atoms, lastBoxBefore[atomIndex] ?? 0).span.end);
            return { line, span, width, indent, forced: item.type === ItemType.Penalty && item.penalty <= -INF_PENALTY, ending: line.hyphenated ? hyphen : undefined };
        });
    };
    const fit = (measure: Measure) => {
        const { width } = measure(0);
        return ParagraphStyle.Breaking.guards.TotalFit(style.breaking) && !hasTabs && width > 0 && width < Infinity
            ? breakParagraph(
                  sums,
                  Array.makeBy(laid.length, (line) => measure(line).width),
                  style.breaking,
              )
            : unbroken(firstFit(measure));
    };
    return {
        fit: (measure: Measure) => layout(fit(measure), measure),
        layoutAt: (offsets: ReadonlySet<number>, measure: Measure) => layout(unbroken(laid.filter(({ atomIndex, segmentBreak }) => atomIndex < final && (segmentBreak._tag === 'Mandatory' || offsets.has(segmentBreak.offset))).map(Struct.get('atomIndex'))), measure),
        measure: (measure: Measure) => {
            const lines = linesAt(fit(measure).breakpoints, measure);
            const heights = lines.map(({ start, atomIndex }) => Line.tallest.combineAll([FLAT, ...atoms.slice(start, atomIndex + 1)]));
            return { lines: lines.length, width: widest(lines), height: Math.sumPrecise(heights.flatMap(({ ascent, descent }) => [ascent, descent])) };
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paragraph };
