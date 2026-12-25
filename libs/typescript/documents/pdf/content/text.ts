import { Locale } from '@rasm/format/locale';
import { BidiLevels } from '@rasm/typography/text/bidi-levels';
import { TextDirection } from '@rasm/typography/text/direction';
import { Span } from '@rasm/typography/text/span';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, type Cause, Effect, Equal, Equivalence, Filter, Function, Number, Option, Order, Predicate, pipe, Record, Result, Schema, SchemaGetter, SchemaTransformation, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import type { DisplayList, PDFDocument } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Role } from '#/interchange/role';

// --- [VALUES] --------------------------------------------------------------------------

const STEXT = { character: { Strikeout: 1, Underline: 2, Synthetic: 4, Bold: 8, Filled: 16, Stroked: 32, Clipped: 64, UnicodeIsCid: 128, UnicodeIsGid: 256, SyntheticLarge: 512, Highlight: 1024 }, joined: 1, visual: 3 } as const;
const MARK = /\p{M}/v;
const MARKS = new RegExp(MARK, 'gv');
const SPACE = /\s+/v;
const AXIS = { rows: ({ minY, maxY }: Box) => ({ start: minY, end: maxY }), columns: ({ minX, maxX }: Box) => ({ start: minX, end: maxX }) } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Format = 'html' | 'xhtml' | 'text' | 'csv';

type Source = { readonly document: PDFDocument; readonly index: number } | DisplayList;

const Bounds = Schema.TemplateLiteralParser([Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite]).pipe(
    Schema.decodeTo(Box, SchemaTransformation.transform({ decode: ([minX, , minY, , maxX, , maxY]) => Struct.pick(Box.fromBounds({ minX, minY, maxX, maxY }), ['x', 'y', 'width', 'height']), encode: ({ x, y, width, height }) => [x, ' ', y, ' ', x + width, ' ', y + height] as const })),
);

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

class TextColor extends Schema.Opaque<TextColor>()(Schema.Struct({ red: Unit, green: Unit, blue: Unit, alpha: Unit })) {
    static readonly of = ({ rgb, alpha }: { readonly rgb: number; readonly alpha: number }): TextColor => ({ red: ((rgb >>> 16) & 255) / 255, green: ((rgb >>> 8) & 255) / 255, blue: (rgb & 255) / 255, alpha: alpha / 255 });
}

const Character = Schema.Struct({ text: Schema.String, quad: Quad, origin: Point, flags: Schema.Array(Schema.Literals(Struct.keys(STEXT.character))) });

const Word = Schema.Struct({ text: Schema.String, quads: Schema.NonEmptyArray(Quad), characters: Schema.NonEmptyArray(Character) });

const Segmenter = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(Intl.Segmenter).check(Schema.makeFilter((segmenter) => segmenter.resolvedOptions().granularity === 'word')), SchemaTransformation.transform({ decode: (locale) => new Intl.Segmenter(locale, { granularity: 'word' }), encode: (segmenter) => segmenter.resolvedOptions().locale })),
);

const Writing = Schema.Literals(['Horizontal', 'Vertical']);

const Justification = Schema.Literals(['Unknown', 'Left', 'Center', 'Right', 'Full']);

const ReadingOrder = Schema.Literals(['Content', 'Structure', 'Geometric']);

const HexNumber = Schema.String.check(Schema.isPattern(/^#?[\da-f]+$/v)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.transform({ decode: (text) => Number.Number.parseInt(text.replace('#', ''), 16), encode: (value) => value.toString(16) })));

const Positions = Schema.String.pipe(
    Schema.decodeTo(Schema.Array(Schema.FiniteFromString).pipe(Schema.refine(Array.isReadonlyArrayNonEmpty)), { decode: SchemaGetter.transform((text: string) => text.split(' ').filter(String.isNonEmpty)), encode: SchemaGetter.transform((values: readonly string[]) => values.join(' ')) }),
);

const Bit = Schema.Literals(['0', '1']).transform([false, true]);

const FontFields = {
    size: Schema.FiniteFromString,
    children: Schema.NonEmptyArray(
        Schema.Struct({
            c: Schema.String,
            quad: Schema.TemplateLiteralParser([Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite]).pipe(
                Schema.decodeTo(
                    Quad,
                    SchemaTransformation.transform({
                        decode: ([ulx, , uly, , urx, , ury, , llx, , lly, , lrx, , lry]) => ({ upperLeft: Point.of(ulx, uly), upperRight: Point.of(urx, ury), lowerLeft: Point.of(llx, lly), lowerRight: Point.of(lrx, lry) }),
                        encode: ({ upperLeft, upperRight, lowerLeft, lowerRight }) => [upperLeft.x, ' ', upperLeft.y, ' ', upperRight.x, ' ', upperRight.y, ' ', lowerLeft.x, ' ', lowerLeft.y, ' ', lowerRight.x, ' ', lowerRight.y] as const,
                    }),
                ),
            ),
            x: Schema.FiniteFromString,
            y: Schema.FiniteFromString,
            bidi: Schema.FiniteFromString,
            color: HexNumber,
            alpha: HexNumber,
            flags: Schema.FiniteFromString,
        }),
    ),
};

const StextLine = Schema.Struct({
    bbox: Bounds,
    wmode: Schema.Literals(['0', '1']).transform(Writing.literals),
    dir: Schema.TemplateLiteralParser([Schema.Finite, ' ', Schema.Finite]).pipe(Schema.decodeTo(Point, SchemaTransformation.transform({ decode: ([x, , y]) => Point.of(x, y), encode: ({ x, y }) => [x, ' ', y] as const }))),
    flags: Schema.FiniteFromString,
    children: Schema.NonEmptyArray(
        Schema.Union([
            Schema.Struct({ name: Schema.String, ...FontFields }),
            Schema.Struct({
                name: Schema.String.check(Schema.isPattern(/^(?:[\dA-F]{2})*$/v)).pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: (hex) => new TextDecoder().decode(Uint8Array.fromHex(hex)), encode: (name) => new TextEncoder().encode(name).toHex().toUpperCase() }))),
                ...FontFields,
            }).pipe(Schema.encodeKeys({ name: 'hexname' })),
        ]),
    ),
});

class TextRun extends Schema.Class<TextRun, { readonly brand: unique symbol }>('Run')({ direction: TextDirection, font: Schema.Struct({ name: Schema.String, size: Schema.Finite }), color: TextColor, bounds: Box, characters: Schema.NonEmptyArray(Character) }) {
    text(): string {
        return this.characters.map(Struct.get('text')).join('');
    }
}

class TextLine extends Schema.Class<TextLine, { readonly brand: unique symbol }>('Line')({ bounds: Box, writing: Writing, baseline: Point, joined: Schema.Boolean, runs: Schema.Array(TextRun), segmenter: Segmenter }) {
    static readonly fromStext = ({ bbox, wmode, dir, flags, children }: typeof StextLine.Type, base: Option.Option<TextDirection>, segmenter: Intl.Segmenter): TextLine => {
        const stream = Array.flatMap(children, ({ name, size, children: characters }) => Array.map(characters, (character) => ({ ...character, font: { name, size } })));
        const content = stream.some(({ bidi }) => bidi === STEXT.visual)
            ? Array.flatMap(
                  Array.groupWith(stream, (next, head) => (next.bidi === 0) === (head.bidi === 0)),
                  (levelRun) => (Array.headNonEmpty(levelRun).bidi === 0 ? levelRun : Array.reverse(levelRun)),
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
        const levels = BidiLevels.of(text, { direction: Option.getOrUndefined(base) }).line(Span.of(text));
        const [, placed] = Array.mapAccum(clusters, 0, (start, cluster) => [start + cluster.text.length, { ...cluster, level: Array.getUnsafe(levels, start) }] as const);
        const logical = BidiLevels.reorder(placed).flatMap(({ cluster, level }) => cluster.map((character) => ({ ...character, direction: TextDirection.ofLevel(level) })));
        const groups = Array.isReadonlyArrayNonEmpty(logical) ? Array.groupWith(logical, Equivalence.Struct({ direction: Equivalence.String, color: Equivalence.Number, alpha: Equivalence.Number, font: Equivalence.Struct({ name: Equivalence.String, size: Equivalence.Number }) })) : [];
        return TextLine.make({
            bounds: bbox,
            writing: wmode,
            baseline: dir,
            joined: (flags & STEXT.joined) !== 0,
            runs: groups.map((group) => {
                const { direction, font, color, alpha, quad } = Array.headNonEmpty(group);
                return TextRun.make({
                    direction,
                    font,
                    color: TextColor.of({ rgb: color, alpha }),
                    bounds: Array.reduce(Array.tailNonEmpty(group), quad.bounds, (box, character) => box.union(character.quad.bounds)),
                    characters: Array.map(group, (character) => ({ text: character.c, quad: character.quad, origin: Point.of(character.x, character.y), flags: Struct.keys(STEXT.character).filter((flag) => (character.flags & STEXT.character[flag]) !== 0) })),
                });
            }),
            segmenter,
        });
    };

    text(): string {
        return this.runs.map((run) => run.text()).join('');
    }
    flow(): readonly (typeof Character.Type)[] {
        return Array.dropRight(this.runs.flatMap(Struct.get('characters')), this.joined ? 1 : 0);
    }
    quad(characters: Array.NonEmptyReadonlyArray<typeof Character.Type>): Quad {
        const ordered = Array.sortWith(characters, (character) => Point.dot(character.quad.center, this.baseline), Order.Number);
        const first = Array.headNonEmpty(ordered).quad;
        const last = Array.lastNonEmpty(ordered).quad;
        return Quad.make({ upperLeft: first.upperLeft, upperRight: last.upperRight, lowerLeft: first.lowerLeft, lowerRight: last.lowerRight });
    }
    words(): readonly (typeof Word.Type)[] {
        const [, spans] = Array.mapAccum(this.runs.values().flatMap(Struct.get('characters')), 0, (start, character) => {
            const end = start + character.text.length;
            return [end, { character, start, end }];
        });
        const [, words] = Array.mapAccum(Iterator.from(this.segmenter.segment(this.text())).filter(Struct.get('isWordLike')), 0, (offset, { segment, index }) => {
            const limit = index + segment.length;
            const covered = Array.unfold(offset, (at) =>
                Array.get(spans, at).pipe(
                    Option.filter(({ start }) => start < limit),
                    Option.map((span) => [span, at + 1] as const),
                ),
            );
            const overlap = covered.findIndex(({ end }) => end > limit);
            const characters = covered.flatMap(({ character, end }) => (end > index ? [character] : []));
            return [offset + (overlap === -1 ? covered.length : overlap), Array.isReadonlyArrayNonEmpty(characters) ? [{ text: segment, quads: Array.of(this.quad(characters)), characters }] : []];
        });
        return words.flat();
    }
}

const Structure = Schema.Array(Schema.Struct({ index: Schema.Int, bounds: Box, role: Schema.Option(Schema.Struct({ name: Schema.String, type: Role })) }));

const Boundary = Schema.Struct({ position: Schema.Finite, uncertainty: Schema.Finite });

const Extent = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

const Cell = Schema.Struct({ row: Schema.Natural, column: Schema.Natural, rowSpan: Extent, columnSpan: Extent, header: Schema.Boolean, bounds: Box, lines: Schema.Array(TextLine) });

const Block = Schema.TaggedUnion({
    Text: { bounds: Box, justification: Justification, lines: Schema.Array(TextLine), structure: Structure },
    Image: { bounds: Box, structure: Structure },
    Vector: { bounds: Box, stroked: Schema.Boolean, rectangle: Schema.Boolean, continues: Schema.Boolean, highlight: Schema.Boolean, strikeout: Schema.Boolean, underline: Schema.Boolean, color: TextColor, structure: Structure },
    Table: { bounds: Box, columns: Schema.NonEmptyArray(Boundary), rows: Schema.NonEmptyArray(Boundary), cells: Schema.Array(Cell), structure: Structure },
});

const StextNode = Schema.TaggedUnion({
    page: { children: Schema.Array(Schema.Unknown) },
    struct: {
        idx: Schema.FiniteFromString,
        bbox: Bounds,
        raw: Schema.optionalKey(Schema.String),
        std: Schema.optionalKey(Schema.Union([Schema.Literals(['NonDtruct']).pipe(Schema.decodeTo(Role.cases.Standard, SchemaTransformation.transform({ decode: (): typeof Role.cases.Standard.Encoded => ({ _tag: 'Standard', type: 'NonStruct' }), encode: () => 'NonDtruct' as const }))), Role.Name])),
        children: Schema.Array(Schema.Unknown),
    },
    block: { bbox: Bounds, justify: Schema.Literals(['unknown', 'left', 'center', 'right', 'full']).transform(Justification.literals), children: Schema.Array(StextLine) },
    image: { bbox: Bounds },
    vector: { bbox: Bounds, stroke: Bit, rectangle: Bit, continues: Bit, mark: Bit, s: Bit, u: Bit, argb: HexNumber },
});

const Grid = Schema.TaggedStruct('grid', { xpos: Positions, xuncertainty: Positions, ypos: Positions, yuncertainty: Positions });

const StextTree = Schema.Union([StextNode, Grid]);

class TextMatching extends Schema.Opaque<TextMatching>()(Schema.Struct({ ignoreCase: Schema.optionalKey(Schema.Boolean), ignoreDiacritics: Schema.optionalKey(Schema.Boolean) })) {
    static readonly fold =
        ({ ignoreCase = false, ignoreDiacritics = false }: TextMatching) =>
        (text: string): string => {
            const bare = ignoreDiacritics ? text.normalize('NFD').replaceAll(MARKS, '') : text;
            return ignoreCase ? bare.toLowerCase() : bare;
        };
}

class TextLayout extends Schema.Class<TextLayout, { readonly brand: unique symbol }>('Layout')({ blocks: Schema.Array(Block) }) {
    static readonly Block = Block;

    text(): string {
        return this.blocks
            .flatMap(passages)
            .map((lines) => `${lines.map((line) => `${line.flow().map(Struct.get('text')).join('')}${line.joined ? '' : '\n'}`).join('')}\n`)
            .join('');
    }
    hasText(): boolean {
        return String.isNonEmpty(this.text().trim());
    }
    words(): readonly (typeof Word.Type)[] {
        return this.blocks.flatMap(passages).flatMap((lines) => lines.flatMap((line) => line.words()));
    }
    search(query: string | RegExp, matching: TextMatching = {}): readonly Array.NonEmptyReadonlyArray<Quad>[] {
        const fold = TextMatching.fold(matching);
        return Option.match(compileQuery(query, matching, fold), { onNone: Array.empty, onSome: (pattern) => searchBlocks(this.blocks, pattern, fold) });
    }
}

const StextOptions = Schema.Struct({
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

const Options = Schema.Struct({ ...StextOptions.fields, direction: Schema.optionalKey(TextDirection), order: Schema.optionalKey(ReadingOrder), locale: Schema.optionalKey(Locale) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const passages = Block.matchOrElse({ Text: ({ lines }): readonly (readonly TextLine[])[] => [lines], Table: ({ cells }) => cells.map(Struct.get('lines')) }, (): readonly (readonly TextLine[])[] => []);

const compileQuery = (query: string | RegExp, matching: TextMatching, fold: (text: string) => string): Option.Option<RegExp> =>
    Option.map(
        Predicate.isRegExp(query) ? Option.liftPredicate(query, ({ source }) => source !== '(?:)') : Option.liftPredicate(fold(query).trim(), String.isNonEmpty).pipe(Option.map((trimmed) => ({ source: trimmed.split(SPACE).map(RegExp.escape).join(SPACE.source), flags: 'u' }))),
        ({ source, flags }) => new RegExp(source, Array.dedupe([...flags, 'g', ...(matching.ignoreCase === true ? ['i'] : [])]).join('')),
    );

const searchBlocks = (blocks: readonly (typeof Block.Type)[], pattern: RegExp, fold: (text: string) => string): readonly Array.NonEmptyReadonlyArray<Quad>[] =>
    blocks.flatMap(passages).flatMap((lines) => {
        const [, units] = Array.mapAccum(
            lines.flatMap((line) =>
                Array.append(
                    Array.map(line.flow(), (character) => ({ text: fold(character.text), place: Option.some({ character, line }) })),
                    { text: line.joined ? '' : '\n', place: Option.none() },
                ),
            ),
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
                    (group) => Array.headNonEmpty(group).line.quad(Array.map(group, Struct.get('character'))),
                ),
            )
            .toArray();
    });

const decodeStextNode = Schema.decodeUnknownEffect(StextTree);

const encoded = (xml: Xml.Element): Readonly<Record<string, unknown>> => ({ ...xml.attributes, _tag: xml.name, children: xml.children.filter((node): node is Xml.Element => !Predicate.isString(node)).map(encoded) });

const decoded = (children: readonly unknown[]): Effect.Effect<readonly (typeof StextTree.Type)[], Schema.SchemaError> => Effect.forEach(children, (child) => decodeStextNode(child));

const entry = ({ idx, bbox, raw, std }: typeof StextNode.cases.struct.Type): (typeof Structure.Type)[number] => ({ index: idx, bounds: bbox, role: Option.all({ name: Option.fromUndefinedOr(raw), type: Option.fromUndefinedOr(std) }) });

const standard =
    (type: (typeof Role.cases.Standard.Type)['type']) =>
    (role: Role): boolean =>
        Equal.equals(role, Role.cases.Standard.make({ type }));

const structOf =
    (type: (typeof Role.cases.Standard.Type)['type']) =>
    (child: typeof StextTree.Type): child is typeof StextNode.cases.struct.Type =>
        StextNode.guards.struct(child) && Option.exists(Option.fromUndefinedOr(child.std), standard(type));

const nearest = (boundaries: Array.NonEmptyReadonlyArray<typeof Boundary.Type>, position: number): number =>
    Array.min(
        Array.map(boundaries, (boundary, index) => ({ index, distance: Math.abs(boundary.position - position) })),
        Order.mapInput(Order.Number, Struct.get('distance')),
    ).index;

const assemble = (tree: readonly (typeof StextTree.Type)[], structure: typeof Structure.Type, line: (stext: typeof StextLine.Type) => TextLine): Effect.Effect<readonly (typeof Block.Type)[], Schema.SchemaError> => {
    const [grids, nodes] = Array.partition(tree, Filter.tagged('grid'));
    return Option.match(Array.head(grids), {
        onNone: () =>
            Effect.forEach(
                nodes,
                StextNode.match({
                    page: ({ children }) => Effect.flatMap(decoded(children), (held) => assemble(held, structure, line)),
                    struct: (struct) => Effect.flatMap(decoded(struct.children), (held) => assemble(held, [...structure, entry(struct)], line)),
                    block: ({ bbox, justify, children }) => Effect.succeed([Block.cases.Text.make({ bounds: bbox, justification: justify, lines: children.map(line), structure })]),
                    image: ({ bbox }) => Effect.succeed([Block.cases.Image.make({ bounds: bbox, structure })]),
                    vector: ({ bbox, stroke, rectangle, continues, mark, s, u, argb }) => Effect.succeed([Block.cases.Vector.make({ bounds: bbox, stroked: stroke, rectangle, continues, highlight: mark, strikeout: s, underline: u, color: TextColor.of({ rgb: argb & 0xff_ff_ff, alpha: argb >>> 24 }), structure })]),
                }),
            ).pipe(Effect.map(Array.flatten)),
        onSome: Effect.fnUntraced(function* ({ xpos, xuncertainty, ypos, yuncertainty }) {
            const columns = Array.zipWith(xpos, xuncertainty, (position, uncertainty) => ({ position, uncertainty }));
            const rows = Array.zipWith(ypos, yuncertainty, (position, uncertainty) => ({ position, uncertainty }));
            const [trs, loose] = Array.partition(nodes, Filter.fromPredicate(structOf('TR')));
            const placed = yield* Effect.forEach(trs, (tr) =>
                Effect.flatMap(decoded(tr.children), (held) => {
                    const [tds, rest] = Array.partition(held, Filter.fromPredicate(structOf('TD')));
                    return Effect.all({
                        cells: Effect.forEach(tds, (td) =>
                            decoded(td.children).pipe(
                                Effect.flatMap((within) => assemble(within, [...structure, entry(tr), entry(td)], line)),
                                Effect.map((within) => {
                                    const [texts, spilled] = Array.partition(within, Filter.tagged('Text'));
                                    const row = nearest(rows, td.bbox.minY);
                                    const column = nearest(columns, td.bbox.minX);
                                    return {
                                        cell: Cell.make({
                                            row,
                                            column,
                                            rowSpan: nearest(rows, td.bbox.maxY) - row,
                                            columnSpan: nearest(columns, td.bbox.maxX) - column,
                                            header: texts.some(({ structure: path }) => path.some(({ role }) => Option.exists(role, ({ type }) => standard('TH')(type)))),
                                            bounds: td.bbox,
                                            lines: texts.flatMap(Struct.get('lines')),
                                        }),
                                        spilled,
                                    };
                                }),
                            ),
                        ),
                        spilled: assemble(rest, [...structure, entry(tr)], line),
                    });
                }),
            );
            const spilled = yield* assemble(loose, structure, line);
            return [
                Block.cases.Table.make({
                    bounds: Box.fromBounds({ minX: Array.headNonEmpty(columns).position, minY: Array.headNonEmpty(rows).position, maxX: Array.lastNonEmpty(columns).position, maxY: Array.lastNonEmpty(rows).position }),
                    columns,
                    rows,
                    cells: placed.flatMap(({ cells }) => cells.map(Struct.get('cell'))),
                    structure,
                }),
                ...placed.flatMap(({ cells, spilled: held }) => [...cells.flatMap(Struct.get('spilled')), ...held]),
                ...spilled,
            ];
        }),
    });
};

const bands = (blocks: readonly (typeof Block.Type)[], extent: (box: Box) => { readonly start: number; readonly end: number }): readonly (readonly (typeof Block.Type)[])[] => {
    const [, banded] = Array.mapAccum(
        Array.sortWith(blocks, (block) => extent(block.bounds).start, Order.Number),
        { end: Number.Number.NEGATIVE_INFINITY, band: 0 },
        (state, block) => {
            const { start, end } = extent(block.bounds);
            const band = start > state.end ? state.band + 1 : state.band;
            return [
                { end: Math.max(state.end, end), band },
                { block, band },
            ] as const;
        },
    );
    return Array.isReadonlyArrayNonEmpty(banded) ? Array.groupWith(banded, (next, head) => next.band === head.band).map(Array.map(Struct.get('block'))) : [];
};

const cut = (blocks: readonly (typeof Block.Type)[], direction: TextDirection): readonly (typeof Block.Type)[] =>
    pipe(
        [bands(blocks, AXIS.rows), TextDirection.reorder(direction, bands(blocks, AXIS.columns))],
        Array.findFirst((parts) => parts.length > 1),
        Option.match({ onNone: () => blocks, onSome: (parts) => parts.flatMap((part) => cut(part, direction)) }),
    );

const READING = {
    Content: { structured: false, arrange: Function.identity },
    Structure: { structured: true, arrange: Function.identity },
    Geometric: {
        structured: false,
        arrange: (blocks, base) =>
            cut(
                blocks,
                Option.getOrElse(base, () =>
                    BidiLevels.of(
                        blocks
                            .flatMap(passages)
                            .flatMap((lines) => lines.map((line) => line.text()))
                            .join(' '),
                    ).base(),
                ),
            ),
    },
} as const satisfies Record<typeof ReadingOrder.Type, { readonly structured: boolean; readonly arrange: (blocks: readonly (typeof Block.Type)[], base: Option.Option<TextDirection>) => readonly (typeof Block.Type)[] }>;

const named = (source: Source): string => ('document' in source ? `page ${source.index + 1}` : 'display list');

const written = Effect.fnUntraced(function* (format: Format | 'stext', sources: readonly Source[], { clipRect, ...flags }: typeof StextOptions.Type & { readonly structured?: boolean }) {
    const subject = `${format} writer`;
    const mupdf = yield* Document.mupdf;
    const buffer = yield* Document.acquire(() => new mupdf.Buffer(), subject);
    const writer = yield* Document.acquire(() => new mupdf.DocumentWriter(buffer, format, { ...Record.mapKeys(flags, String.kebabCase), ...Record.getSomes({ 'clip-rect': Option.map(Option.fromUndefinedOr(clipRect), (clip) => Document.box.set(clip).join(':')) }) }), subject, { _tag: 'Unsupported', engine: 'mupdf' });
    yield* Effect.forEach(
        sources,
        (source) =>
            Effect.gen(function* () {
                const drawn = 'document' in source ? yield* Document.page(source.document, source.index) : source;
                const device = yield* Document.acquire(() => writer.beginPage(drawn.getBounds()), `${named(source)} ${format}`);
                yield* Effect.try({
                    try: () => {
                        drawn.run(device, mupdf.Matrix.identity);
                        writer.endPage();
                    },
                    catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, `${named(source)} ${format}`),
                });
            }).pipe(Effect.scoped),
        { discard: true },
    );
    return yield* Effect.try({
        try: () => {
            writer.close();
            return buffer.asString();
        },
        catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, subject),
    });
}, Effect.scoped);

const extract = Effect.fn('Text.extract')(function* (source: Source, { direction, order = 'Content', locale, ...flags }: typeof Options.Type = {}) {
    const subject = `${named(source)} stext`;
    const reading = READING[order];
    const xml = yield* written('stext', [source], { ...flags, structured: reading.structured });
    const tree = yield* Stream.make(xml).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['document', 'page'], { maxElementSize: Infinity })), Stream.map(encoded), Stream.runCollect, Effect.mapError(PdfError.from({ _tag: 'Malformed' }, subject)));
    const base = Option.fromUndefinedOr(direction);
    const segmenter = new Intl.Segmenter(locale, { granularity: 'word' });
    return yield* Effect.flatMap(decoded(tree), (held) => assemble(held, [], (stext) => TextLine.fromStext(stext, base, segmenter))).pipe(Effect.mapBoth({ onFailure: PdfError.from({ _tag: 'Malformed' }, subject), onSuccess: (arranged) => TextLayout.make({ blocks: reading.arrange(arranged, base) }) }));
});

const pages = (document: PDFDocument, { pages: selected, ...options }: typeof Options.Type & { readonly pages?: readonly number[] } = {}): Stream.Stream<{ readonly page: number; readonly layout: TextLayout }, PdfError | Cause.NoSuchElementError> =>
    Stream.fromIterable(selected ?? Document.indices(document)).pipe(Stream.mapEffect((page) => Effect.map(extract({ document, index: page }, options), (layout) => ({ page, layout }))));

const Text = {
    Options,
    Word,
    extract,
    pages,
    search: (document: PDFDocument, query: string | RegExp, options: typeof Options.Type & TextMatching & { readonly pages?: readonly number[] } = {}) => {
        const matching = Struct.pick(options, Struct.keys(TextMatching.fields));
        const fold = TextMatching.fold(matching);
        return Option.match(compileQuery(query, matching, fold), {
            onNone: () => Stream.empty,
            onSome: (pattern) =>
                pages(document, Struct.omit(options, Struct.keys(TextMatching.fields))).pipe(
                    Stream.map(({ page, layout }) => searchBlocks(layout.blocks, pattern, fold).map((quads) => ({ page, quads }))),
                    Stream.flattenIterable,
                ),
        });
    },
    write: Effect.fn('Text.write')(function* (document: PDFDocument, format: Format, { pages: selected = Document.indices(document), ...flags }: typeof StextOptions.Type & { readonly pages?: readonly number[] } = {}) {
        return yield* written(
            format,
            selected.map((index) => ({ document, index })),
            flags,
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Text, TextColor, TextLayout, TextLine, TextMatching, TextRun };
