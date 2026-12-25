import { Locale } from '@rasm/intl/locale';
import { BidiLevels } from '@rasm/typesetting/text/bidi-levels';
import { TextDirection } from '@rasm/typesetting/text/direction';
import { Span } from '@rasm/typesetting/text/span';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Equivalence, Filter, Function, Number, Option, Order, pipe, Predicate, Record, Result, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import type { Document } from '#/document';
import { Mupdf } from '#/engines/mupdf';
import { PdfError } from '#/errors';
import { Role } from '#/interchange/role';
import type { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

const FLAGS = { Strikeout: 1, Underline: 2, Synthetic: 4, Bold: 8, Filled: 16, Stroked: 32, Clipped: 64, UnicodeIsCid: 128, UnicodeIsGid: 256, SyntheticLarge: 512, Highlight: 1024 } as const;
const JOINED = 1;
const VISUAL_ORDER = 3;
const MARK = /\p{M}/v;
const MARKS = new RegExp(MARK, 'gv');
const SPACE = /\s+/v;
const UNREADABLE = /(?<=<char c=")&#x[\da-f]+;(?=" hexc=)/gv;
const FONT_NAME = /(?<=^<font name=").*(?=" size="[^"]*">$)/gmv;
const AXES = { rows: ({ minY, maxY }: Box) => ({ start: minY, end: maxY }), columns: ({ minX, maxX }: Box) => ({ start: minX, end: maxX }) } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Color = Schema.Struct({ red: Unit, green: Unit, blue: Unit, alpha: Unit });

const Character = Schema.Struct({ text: Schema.String, quad: Quad, origin: Point, flags: Schema.Array(Schema.Literals(Struct.keys(FLAGS))) });

const Word = Schema.Struct({ text: Schema.String, quads: Schema.NonEmptyArray(Quad), characters: Schema.NonEmptyArray(Character) });

const Writing = Schema.Literals(['Horizontal', 'Vertical']);

const Justification = Schema.Literals(['Unknown', 'Left', 'Center', 'Right', 'Full']);

const Run = Schema.Struct({ text: Schema.String, direction: TextDirection, font: Schema.Struct({ name: Schema.String, size: Schema.Finite }), color: Color, bounds: Box, characters: Schema.NonEmptyArray(Character) });

const Line = Schema.Struct({ text: Schema.String, bounds: Box, writing: Writing, baseline: Point, joined: Schema.Boolean, runs: Schema.Array(Run) });

const Structure = Schema.Array(Schema.Struct({ index: Schema.Int, bounds: Box, role: Schema.Option(Schema.Struct({ name: Schema.String, type: Role })) }));

const Boundary = Schema.Struct({ position: Schema.Finite, uncertainty: Schema.Finite });

const Extent = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

const Cell = Schema.Struct({ row: Schema.Natural, column: Schema.Natural, rowSpan: Extent, columnSpan: Extent, header: Schema.Boolean, bounds: Box, lines: Schema.Array(Line) });

const Block = Schema.TaggedUnion({
    Text: { bounds: Box, justification: Justification, lines: Schema.Array(Line), structure: Structure },
    Image: { bounds: Box, structure: Structure },
    Vector: { bounds: Box, stroked: Schema.Boolean, rectangle: Schema.Boolean, continues: Schema.Boolean, highlight: Schema.Boolean, strikeout: Schema.Boolean, underline: Schema.Boolean, color: Color, structure: Structure },
    Table: { bounds: Box, columns: Schema.NonEmptyArray(Boundary), rows: Schema.NonEmptyArray(Boundary), cells: Schema.Array(Cell), structure: Structure },
});

const Extraction = Schema.Struct({
    clipRect: Schema.optionalKey(Box),
    ...Struct.Record(
        [
            'preserveImages',
            'preserveLigatures',
            'preserveSpans',
            'preserveWhitespace',
            'inhibitSpaces',
            'paragraphBreak',
            'dehyphenate',
            'ignoreActualtext',
            'useCidForUnknownUnicode',
            'useGidForUnknownUnicode',
            'accurateBboxes',
            'accurateAscenders',
            'accurateSideBearings',
            'collectStyles',
            'clip',
            'vectors',
            'lazyVectors',
            'fuzzyVectors',
            'segment',
            'tableHunt',
        ],
        Schema.optionalKey(Schema.Boolean),
    ),
});

const Options = Schema.Struct({ ...Extraction.fields, direction: Schema.optionalKey(TextDirection), order: Schema.optionalKey(Schema.Literals(['Content', 'Structure', 'Geometric'])), locale: Schema.optionalKey(Locale) });

const Matching = Schema.Struct({ ignoreCase: Schema.optionalKey(Schema.Boolean), ignoreDiacritics: Schema.optionalKey(Schema.Boolean) });

const SearchOptions = Schema.Struct({ ...Options.fields, ...Matching.fields, pages: Schema.Natural.pipe(Schema.Array, Schema.optionalKey) });

class TextLayout extends Schema.Class<TextLayout, { readonly brand: unique symbol }>('Layout')({ blocks: Schema.Array(Block), locale: Schema.optionalKey(Locale) }) {
    static readonly Options = Options;
    static readonly SearchOptions = SearchOptions;
    static readonly Word = Word;
    static readonly Line = Line;
    static readonly Block = Block;

    static readonly of = Effect.fn('TextLayout.of')(function* (page: Page, { direction, order = 'Content', locale, ...extraction }: typeof Options.Type = {}) {
        const xml = yield* page.use((_page, _pdf, library, own, content) => Mupdf.write('stext', [content], { ...switches(Struct.pick(extraction, Struct.keys(Extraction.fields))), structured: order === 'Structure' }, library, own));
        const wellFormed = xml.replaceAll(UNREADABLE, '\uFFFD').replaceAll(FONT_NAME, (name) => name.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('"', '&quot;'));
        const nodes = yield* Effect.fromResult(Xml.parse(wellFormed, { maxElementSize: Infinity })).pipe(
            Effect.flatMap((root) => Effect.forEach(Xml.children(root, 'page'), (element) => decodeNodes(encoded(element).children))),
            Effect.mapError(PdfError.from({ _tag: 'Malformed' }, `page ${page.index + 1} text`)),
        );
        const blocks = assembled(nodes.flat(), [], (line) => lineOf(line, direction));
        return TextLayout.make({
            blocks:
                order === 'Geometric'
                    ? cut(
                          blocks,
                          direction ??
                              BidiLevels.of(
                                  blocks
                                      .flatMap(passages)
                                      .flatMap(Array.map(Struct.get('text')))
                                      .join(' '),
                              ).base(),
                      )
                    : blocks,
            ...(locale !== undefined && { locale }),
        });
    });

    static readonly search = (document: Document, query: string | RegExp, { pages, ...options }: typeof SearchOptions.Type = {}): Stream.Stream<{ readonly page: number; readonly quads: Array.NonEmptyReadonlyArray<Quad> }, PdfError> =>
        document.pages((page) => Effect.map(TextLayout.of(page, options), (layout) => layout.search(query, options).map((quads) => ({ page: page.index, quads }))), pages).pipe(Stream.flattenIterable);

    static readonly write = Effect.fn('TextLayout.write')((document: Document, format: 'html' | 'xhtml' | 'text' | 'csv', { pages = document.indices, ...extraction }: typeof Extraction.Type & { readonly pages?: readonly number[] } = {}) =>
        document.use(`${format} writer`, (pdf, library, own) =>
            Mupdf.write(
                format,
                pages.map((index) => own(pdf.loadPage(index))),
                switches(extraction),
                library,
                own,
            ),
        ),
    );

    static readonly words = (lines: readonly (typeof Line.Type)[], locale?: Locale): readonly (typeof Word.Type)[] => {
        const segmenter = new Intl.Segmenter(locale, { granularity: 'word' });
        return lines.flatMap((line) => divided(line, segmenter));
    };

    static readonly fold =
        ({ ignoreCase = false, ignoreDiacritics = false }: typeof Matching.Type) =>
        (text: string): string => {
            const bare = ignoreDiacritics ? text.normalize('NFD').replaceAll(MARKS, '') : text;
            return ignoreCase ? bare.toLowerCase() : bare;
        };

    get text(): string {
        return this.blocks
            .flatMap(passages)
            .map((lines) => `${lines.map((line) => `${shown(line).map(Struct.get('text')).join('')}${line.joined ? '' : '\n'}`).join('')}\n`)
            .join('');
    }

    get hasText(): boolean {
        return String.isNonEmpty(this.text.trim());
    }

    get words(): readonly (typeof Word.Type)[] {
        return TextLayout.words(this.blocks.flatMap(passages).flat(), this.locale);
    }

    search(query: string | RegExp, matching: typeof Matching.Type = {}): readonly Array.NonEmptyReadonlyArray<Quad>[] {
        const fold = TextLayout.fold(matching);
        const { source, flags } = Predicate.isRegExp(query) ? query : { source: fold(query).trim().split(SPACE).map(RegExp.escape).join(SPACE.source), flags: 'u' };
        const pattern = new RegExp(source, Array.dedupe([...flags, 'g', ...(matching.ignoreCase === true ? ['i'] : [])]).join(''));
        return this.blocks.flatMap(passages).flatMap((lines) => {
            const [, units] = Array.mapAccum(
                lines.flatMap((line) => [...shown(line).map((character) => ({ text: fold(character.text), place: Option.some({ character, line }) })), { text: line.joined ? '' : '\n', place: Option.none() }]),
                0,
                (start, unit) => [start + unit.text.length, { ...unit, start, end: start + unit.text.length }] as const,
            );
            return units
                .map(Struct.get('text'))
                .join('')
                .matchAll(pattern)
                .filter(([matched]) => String.isNonEmpty(matched))
                .map((match) => Array.filterMap(units, ({ start, end, place }) => (start < match.index + match[0].length && end > match.index ? Result.fromOption(place, Function.constVoid) : Result.failVoid)))
                .filter((places) => Array.isArrayNonEmpty(places))
                .map((places) =>
                    Array.map(
                        Array.groupWith(places, (next, head) => next.line === head.line),
                        (group) => spanned(Array.headNonEmpty(group).line, Array.map(group, Struct.get('character'))),
                    ),
                )
                .toArray();
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const passages = Block.matchOrElse({ Text: ({ lines }): readonly (readonly (typeof Line.Type)[])[] => [lines], Table: ({ cells }) => cells.map(Struct.get('lines')) }, () => []);

const shown = ({ runs, joined }: typeof Line.Type): readonly (typeof Character.Type)[] => Array.dropRight(runs.flatMap(Struct.get('characters')), joined ? 1 : 0);

const spanned = ({ baseline }: typeof Line.Type, characters: Array.NonEmptyReadonlyArray<typeof Character.Type>): Quad => {
    const ordered = Array.sortWith(Array.map(characters, Struct.get('quad')), (quad) => Point.dot(quad.center, baseline), Order.Number);
    const { upperLeft, lowerLeft } = Array.headNonEmpty(ordered);
    const { upperRight, lowerRight } = Array.lastNonEmpty(ordered);
    return Quad.make({ upperLeft, upperRight, lowerLeft, lowerRight });
};

const divided = (line: typeof Line.Type, segmenter: Intl.Segmenter): readonly (typeof Word.Type)[] => {
    const [, spans] = Array.mapAccum(line.runs.flatMap(Struct.get('characters')), 0, (start, character) => [start + character.text.length, { character, start, end: start + character.text.length }] as const);
    const [, words] = Array.mapAccum(Iterator.from(segmenter.segment(line.text)).filter(Struct.get('isWordLike')), 0, (offset, { segment, index }) => {
        const limit = index + segment.length;
        const covered = Array.takeWhile(spans.slice(offset), ({ start }) => start < limit);
        const characters = covered.flatMap(({ character, end }) => (end > index ? [character] : []));
        return [offset + Array.takeWhile(covered, ({ end }) => end <= limit).length, Array.isReadonlyArrayNonEmpty(characters) ? [{ text: segment, quads: Array.of(spanned(line, characters)), characters }] : []] as const;
    });
    return words.flat();
};

// --- [ENGINE_TEXT]

const switches = ({ clipRect, ...flags }: typeof Extraction.Type) => ({ ...Record.mapKeys(flags, String.kebabCase), ...(clipRect !== undefined && { 'clip-rect': clipRect.toTuple().join(':') }) });

const spelled = <Target extends Schema.Top>(target: Target, read: (values: readonly number[]) => Target['Encoded']) =>
    Schema.String.pipe(Schema.decodeTo(target, { decode: SchemaGetter.transform((text: string) => read(text.split(' ').map(Number.Number))), encode: SchemaGetter.forbidden(() => 'engine text is read alone') }));

const Bounds = spelled(Box, ([minX = 0, minY = 0, maxX = 0, maxY = 0]) => Struct.pick(Box.fromBounds({ minX, minY, maxX, maxY }), ['x', 'y', 'width', 'height']));

const Positions = Schema.String.pipe(Schema.decodeTo(Schema.Array(Schema.Finite).pipe(Schema.refine(Array.isReadonlyArrayNonEmpty)), { decode: SchemaGetter.transform((text: string) => text.split(' ').filter(String.isNonEmpty).map(Number.Number)), encode: SchemaGetter.forbidden(() => 'engine text is read alone') }));

const HexNumber = Schema.String.check(Schema.isPattern(/^#?[\da-f]+$/v)).pipe(Schema.decodeTo(Schema.Int, { decode: SchemaGetter.transform((text: string) => Number.Number.parseInt(text.replace('#', ''), 16)), encode: SchemaGetter.forbidden(() => 'engine text is read alone') }));

const Bit = Schema.Literals(['0', '1']).transform([false, true]);

const FontFields = {
    size: Schema.FiniteFromString,
    children: Schema.NonEmptyArray(
        Schema.Struct({
            c: Schema.String,
            quad: spelled(Quad, ([ulx = 0, uly = 0, urx = 0, ury = 0, llx = 0, lly = 0, lrx = 0, lry = 0]) => ({ upperLeft: Point.of(ulx, uly), upperRight: Point.of(urx, ury), lowerLeft: Point.of(llx, lly), lowerRight: Point.of(lrx, lry) })),
            x: Schema.FiniteFromString,
            y: Schema.FiniteFromString,
            bidi: Schema.FiniteFromString,
            color: HexNumber,
            alpha: HexNumber,
            flags: Schema.FiniteFromString,
        }),
    ),
};

const EngineLine = Schema.Struct({
    bbox: Bounds,
    wmode: Schema.Literals(['0', '1']).transform(Writing.literals),
    dir: spelled(Point, Point.fromTuple),
    flags: Schema.FiniteFromString,
    children: Schema.NonEmptyArray(
        Schema.Union([
            Schema.Struct({ name: Schema.String, ...FontFields }),
            Schema.Struct({ name: Schema.String.pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform((hex: string) => new TextDecoder().decode(Uint8Array.fromHex(hex))), encode: SchemaGetter.forbidden(() => 'engine text is read alone') })), ...FontFields }).pipe(Schema.encodeKeys({ name: 'hexname' })),
        ]),
    ),
});

type EngineNode = EngineStruct | (typeof EngineLeaf)['Type'];

class EngineStruct extends Schema.Opaque<EngineStruct>()(
    Schema.TaggedStruct('struct', {
        idx: Schema.FiniteFromString,
        bbox: Bounds,
        raw: Schema.OptionFromOptionalKey(Schema.String),
        std: Schema.OptionFromOptionalKey(Schema.Union([Schema.Literals(['NonDtruct']).transform(['NonStruct']), Role])),
        children: Schema.Array(Schema.suspend((): Schema.Codec<EngineNode, unknown> => EngineNode)),
    }),
) {}

const EngineLeaf = Schema.Union([
    Schema.TaggedStruct('block', { bbox: Bounds, justify: Schema.Literals(['unknown', 'left', 'center', 'right', 'full']).transform(Justification.literals), children: Schema.Array(EngineLine) }),
    Schema.TaggedStruct('image', { bbox: Bounds }),
    Schema.TaggedStruct('vector', { bbox: Bounds, stroke: Bit, rectangle: Bit, continues: Bit, mark: Bit, s: Bit, u: Bit, argb: HexNumber }),
    Schema.TaggedStruct('grid', { xpos: Positions, xuncertainty: Positions, ypos: Positions, yuncertainty: Positions }),
]);

const EngineNode = Schema.Union([EngineStruct, ...EngineLeaf.members]).pipe(Schema.toTaggedUnion('_tag'));

const decodeNodes = Schema.decodeUnknownEffect(Schema.Array(EngineNode));

const encoded = (xml: Xml.Element): Readonly<Record<string, unknown>> & { readonly children: readonly unknown[] } => ({ ...xml.attributes, _tag: xml.name, children: xml.children.flatMap((node) => (Predicate.isString(node) ? [] : [encoded(node)])) });

const painted = (rgb: number, alpha: number): typeof Color.Type => ({ red: ((rgb >>> 16) & 255) / 255, green: ((rgb >>> 8) & 255) / 255, blue: (rgb & 255) / 255, alpha: alpha / 255 });

const lineOf = ({ bbox, wmode, dir, flags, children }: typeof EngineLine.Type, direction: TextDirection | undefined): typeof Line.Type => {
    const stream = Array.flatMap(children, ({ name, size, children: characters }) => Array.map(characters, (character) => ({ ...character, font: { name, size } })));
    const content = stream.some(({ bidi }) => bidi === VISUAL_ORDER)
        ? Array.flatMap(
              Array.groupWith(stream, (next, head) => (next.bidi === 0) === (head.bidi === 0)),
              (level) => (Array.headNonEmpty(level).bidi === 0 ? level : Array.reverse(level)),
          )
        : stream;
    const clusters = Array.map(
        Array.sortWith(
            Array.groupWith(content, (next) => MARK.test(next.c)),
            (cluster) => Point.dot(Array.headNonEmpty(cluster).quad.center, dir),
            Order.Number,
        ),
        (cluster) => ({ cluster, text: cluster.map(Struct.get('c')).join('') }),
    );
    const text = clusters.map(Struct.get('text')).join('');
    const levels = BidiLevels.of(text, { direction }).line(Span.of(text));
    const [, placed] = Array.mapAccum(clusters, 0, (start, cluster) => [start + cluster.text.length, { ...cluster, level: Array.getUnsafe(levels, start) }] as const);
    const logical = BidiLevels.reorder(placed).flatMap(({ cluster, level }) => cluster.map((character) => ({ ...character, direction: TextDirection.ofLevel(level) })));
    const groups = Array.isReadonlyArrayNonEmpty(logical) ? Array.groupWith(logical, Equivalence.Struct({ direction: Equivalence.String, color: Equivalence.Number, alpha: Equivalence.Number, font: Equivalence.Struct({ name: Equivalence.String, size: Equivalence.Number }) })) : [];
    return {
        text: logical.map(Struct.get('c')).join(''),
        bounds: bbox,
        writing: wmode,
        baseline: dir,
        joined: (flags & JOINED) !== 0,
        runs: groups.map((group) => {
            const { color, alpha, ...shared } = Array.headNonEmpty(group);
            return {
                text: group.map(Struct.get('c')).join(''),
                ...Struct.pick(shared, ['direction', 'font']),
                color: painted(color, alpha),
                bounds: Box.fromPoints(Array.flatMap(group, ({ quad }) => quad.corners)).value,
                characters: Array.map(group, (character) => ({ text: character.c, quad: character.quad, origin: Point.of(character.x, character.y), flags: Struct.keys(FLAGS).filter((flag) => (character.flags & FLAGS[flag]) !== 0) })),
            };
        }),
    };
};

// --- [LAYOUT]

const entry = ({ idx, bbox, raw, std }: EngineStruct): (typeof Structure.Type)[number] => ({ index: idx, bounds: bbox, role: Option.all({ name: raw, type: std }) });

const structured = (role: Role) => Filter.fromPredicate((node: EngineNode): node is EngineStruct => node._tag === 'struct' && Option.contains(node.std, role));

const nearest = (boundaries: Array.NonEmptyReadonlyArray<typeof Boundary.Type>, position: number): number =>
    Array.min(
        Array.map(boundaries, (boundary, index) => ({ index, distance: Math.abs(boundary.position - position) })),
        Order.mapInput(Order.Number, Struct.get('distance')),
    ).index;

const assembled = (nodes: readonly EngineNode[], structure: typeof Structure.Type, line: (engine: typeof EngineLine.Type) => typeof Line.Type): readonly (typeof Block.Type)[] =>
    Option.match(Array.findFirst(nodes, EngineNode.guards.grid), {
        onNone: () =>
            nodes.flatMap(
                EngineNode.match({
                    struct: (struct) => assembled(struct.children, [...structure, entry(struct)], line),
                    block: ({ bbox, justify, children }) => [Block.cases.Text.make({ bounds: bbox, justification: justify, lines: children.map(line), structure })],
                    image: ({ bbox }) => [Block.cases.Image.make({ bounds: bbox, structure })],
                    vector: ({ bbox, stroke, rectangle, continues, mark, s, u, argb }) => [Block.cases.Vector.make({ bounds: bbox, stroked: stroke, rectangle, continues, highlight: mark, strikeout: s, underline: u, color: painted(argb & 0xff_ff_ff, argb >>> 24), structure })],
                    grid: () => [],
                }),
            ),
        onSome: ({ xpos, xuncertainty, ypos, yuncertainty }) => {
            const columns = Array.zipWith(xpos, xuncertainty, (position, uncertainty) => ({ position, uncertainty }));
            const rows = Array.zipWith(ypos, yuncertainty, (position, uncertainty) => ({ position, uncertainty }));
            const [bands, loose] = Array.partition(nodes, structured('TR'));
            const [cells, spilled] = Array.unzip(
                bands.map((band) => {
                    const [fields, rest] = Array.partition(band.children, structured('TD'));
                    const held = fields.map((field) => {
                        const [texts, others] = Array.partition(assembled(field.children, [...structure, entry(band), entry(field)], line), Filter.tagged('Text'));
                        const row = nearest(rows, field.bbox.minY);
                        const column = nearest(columns, field.bbox.minX);
                        const header = texts.some((text) => text.structure.some(({ role }) => Option.exists(role, ({ type }) => type === 'TH')));
                        return [Cell.make({ row, column, rowSpan: nearest(rows, field.bbox.maxY) - row, columnSpan: nearest(columns, field.bbox.maxX) - column, header, bounds: field.bbox, lines: texts.flatMap(Struct.get('lines')) }), others] as const;
                    });
                    return [held.map(([cell]) => cell), [...held.flatMap(([, others]) => others), ...assembled(rest, [...structure, entry(band)], line)]] as const;
                }),
            );
            return [
                Block.cases.Table.make({ bounds: Box.fromBounds({ minX: Array.headNonEmpty(columns).position, minY: Array.headNonEmpty(rows).position, maxX: Array.lastNonEmpty(columns).position, maxY: Array.lastNonEmpty(rows).position }), columns, rows, cells: cells.flat(), structure }),
                ...spilled.flat(),
                ...assembled(
                    loose.filter(({ _tag }) => _tag !== 'grid'),
                    structure,
                    line,
                ),
            ];
        },
    });

const banded = (blocks: readonly (typeof Block.Type)[], extent: (box: Box) => { readonly start: number; readonly end: number }): readonly (readonly (typeof Block.Type)[])[] => {
    const [, placed] = Array.mapAccum(
        Array.sortWith(blocks, (block) => extent(block.bounds).start, Order.Number),
        { end: -Infinity, band: 0 },
        (state, block) => {
            const { start, end } = extent(block.bounds);
            const band = start > state.end ? state.band + 1 : state.band;
            return [
                { end: Math.max(state.end, end), band },
                { block, band },
            ] as const;
        },
    );
    return Array.isReadonlyArrayNonEmpty(placed) ? Array.groupWith(placed, (next, head) => next.band === head.band).map(Array.map(Struct.get('block'))) : [];
};

const cut = (blocks: readonly (typeof Block.Type)[], direction: TextDirection): readonly (typeof Block.Type)[] =>
    pipe(
        [banded(blocks, AXES.rows), TextDirection.reorder(direction, banded(blocks, AXES.columns))],
        Array.findFirst((parts) => parts.length > 1),
        Option.match({ onNone: () => blocks, onSome: (parts) => parts.flatMap((part) => cut(part, direction)) }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextLayout };
