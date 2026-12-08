import { BidiInfo } from '@rasm/typography/text/bidi';
import { Direction } from '@rasm/typography/text/direction';
import { Span as TextSpan } from '@rasm/typography/text/span';
import { Box } from '@rasm/vector/box';
import { Point } from '@rasm/vector/point';
import { DOMParser, type Element, onWarningStopParsing } from '@xmldom/xmldom';
import { Array, Effect, Equivalence, Number, Option, Order, Predicate, Record, Schema, SchemaGetter, SchemaTransformation, Stream, String, Struct } from 'effect';
import { Buffer, DocumentWriter, Matrix, type PDFDocument } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEXT = {
    character: { Strikeout: 1, Underline: 2, Synthetic: 4, Bold: 8, Filled: 16, Stroked: 32, Clipped: 64, UnicodeIsCid: 128, UnicodeIsGid: 256, SyntheticLarge: 512 },
    joined: 1,
    visual: 3,
} as const;
const MARK = /\p{M}/u;
const SPACE = /\s+/u;

// --- [MODELS] --------------------------------------------------------------------------

const Bounds = Schema.TemplateLiteralParser([Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite, ' ', Schema.Finite]).pipe(
    Schema.decodeTo(
        Box,
        SchemaTransformation.transform({
            decode: ([minX, , minY, , maxX, , maxY]) => Struct.pick(Box.fromBounds({ minX, minY, maxX, maxY }), ['x', 'y', 'width', 'height']),
            encode: ({ x, y, width, height }) => [x, ' ', y, ' ', x + width, ' ', y + height] as const,
        }),
    ),
);

class Quad extends Schema.Opaque<Quad>()(Schema.Struct({ upperLeft: Point, upperRight: Point, lowerLeft: Point, lowerRight: Point })) {
    static readonly bounds = (quad: Quad): Box => {
        const corners = [quad.upperLeft, quad.upperRight, quad.lowerLeft, quad.lowerRight] as const;
        const xs = Array.map(corners, Struct.get('x'));
        const ys = Array.map(corners, Struct.get('y'));
        return Box.fromBounds({ minX: Array.min(xs, Number.Order), minY: Array.min(ys, Number.Order), maxX: Array.max(xs, Number.Order), maxY: Array.max(ys, Number.Order) });
    };
    static readonly along = ({ upperLeft, lowerRight }: Quad, baseline: Point): number => ((upperLeft.x + lowerRight.x) * baseline.x + (upperLeft.y + lowerRight.y) * baseline.y) / 2;
}

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

class Color extends Schema.Opaque<Color>()(Schema.Struct({ red: Unit, green: Unit, blue: Unit, alpha: Unit })) {
    static readonly of = ({ rgb, alpha }: { readonly rgb: number; readonly alpha: number }): Color => ({ red: ((rgb >>> 16) & 255) / 255, green: ((rgb >>> 8) & 255) / 255, blue: (rgb & 255) / 255, alpha: alpha / 255 });
}

class Character extends Schema.Opaque<Character>()(Schema.Struct({ text: Schema.String, quad: Quad, origin: Point, flags: Schema.Array(Schema.Literals(Struct.keys(STEXT.character))) })) {}

const Writing = Schema.Literals(['Horizontal', 'Vertical']);

const Justification = Schema.Literals(['Unknown', 'Left', 'Center', 'Right', 'Full']);

const HexNumber = Schema.String.check(Schema.isPattern(/^#?[\da-f]+$/u)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.transform({ decode: (text) => Number.Number.parseInt(text.replace('#', ''), 16), encode: (value) => value.toString(16) })));

const Positions = Schema.String.pipe(
    Schema.decodeTo(Schema.Array(Schema.FiniteFromString), {
        decode: SchemaGetter.transform((text: string) => text.split(' ').filter(String.isNonEmpty)),
        encode: SchemaGetter.transform((values: readonly string[]) => values.join(' ')),
    }),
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

class StextLine extends Schema.Opaque<StextLine>()(
    Schema.Struct({
        bbox: Bounds,
        wmode: Schema.Literals(['0', '1']).transform(Writing.literals),
        dir: Schema.TemplateLiteralParser([Schema.Finite, ' ', Schema.Finite]).pipe(Schema.decodeTo(Point, SchemaTransformation.transform({ decode: ([x, , y]) => Point.of(x, y), encode: ({ x, y }) => [x, ' ', y] as const }))),
        flags: Schema.FiniteFromString,
        children: Schema.NonEmptyArray(
            Schema.Union([
                Schema.Struct({ name: Schema.String, ...FontFields }),
                Schema.Struct({
                    name: Schema.String.check(Schema.isPattern(/^(?:[\dA-F]{2})*$/u)).pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: (hex) => new TextDecoder().decode(Uint8Array.fromHex(hex)), encode: (name) => new TextEncoder().encode(name).toHex().toUpperCase() }))),
                    ...FontFields,
                }).pipe(Schema.encodeKeys({ name: 'hexname' })),
            ]),
        ),
    }),
) {}

class Span extends Schema.Class<Span, { readonly brand: unique symbol }>('Span')({
    direction: Direction,
    font: Schema.Struct({ name: Schema.String, size: Schema.Finite }),
    color: Color,
    bounds: Box,
    characters: Schema.NonEmptyArray(Character),
}) {
    text(): string {
        return this.characters.map(Struct.get('text')).join('');
    }
}

class Line extends Schema.Class<Line, { readonly brand: unique symbol }>('Line')({
    bounds: Box,
    writing: Writing,
    baseline: Point,
    joined: Schema.Boolean,
    spans: Schema.Array(Span),
}) {
    static readonly fromStext = ({ bbox, wmode, dir, flags, children }: StextLine, direction: Option.Option<Direction>): Line => {
        const stream = Array.flatMap(children, ({ name, size, children: characters }) => Array.map(characters, (character) => ({ ...character, font: { name, size } })));
        const content = stream.some(({ bidi }) => bidi === STEXT.visual)
            ? Array.flatMap(
                  Array.groupWith(stream, (next, head) => (next.bidi === 0) === (head.bidi === 0)),
                  (run) => (Array.headNonEmpty(run).bidi === 0 ? run : Array.reverse(run)),
              )
            : stream;
        const clusters = Array.map(
            Array.sortWith(
                Array.groupWith(content, (next) => MARK.test(next.c)),
                (cluster) => Quad.along(Array.headNonEmpty(cluster).quad, dir),
                Order.Number,
            ),
            (cluster) => ({ cluster, text: cluster.map(Struct.get('c')).join('') }),
        );
        const text = clusters.map(Struct.get('text')).join('');
        const levels = BidiInfo.of(text, direction).line(TextSpan.of(text));
        const [, placed] = Array.mapAccum(clusters, 0, (start, cluster) => [start + cluster.text.length, { ...cluster, level: Array.getUnsafe(levels, start) }] as const);
        const logical = BidiInfo.reorder(placed).flatMap(({ cluster, level }) => cluster.map((character) => ({ ...character, direction: Direction.ofLevel(level) })));
        const runs = Array.isReadonlyArrayNonEmpty(logical) ? Array.groupWith(logical, Equivalence.Struct({ direction: Equivalence.String, color: Equivalence.Number, alpha: Equivalence.Number, font: Equivalence.Struct({ name: Equivalence.String, size: Equivalence.Number }) })) : [];
        return Line.make({
            bounds: bbox,
            writing: wmode,
            baseline: dir,
            joined: (flags & STEXT.joined) !== 0,
            spans: runs.map((run) => {
                const { direction, font, color, alpha, quad } = Array.headNonEmpty(run);
                return Span.make({
                    direction,
                    font,
                    color: Color.of({ rgb: color, alpha }),
                    bounds: Array.reduce(Array.tailNonEmpty(run), Quad.bounds(quad), (box, character) => box.union(Quad.bounds(character.quad))),
                    characters: Array.map(run, (character) => ({ text: character.c, quad: character.quad, origin: Point.of(character.x, character.y), flags: Struct.keys(STEXT.character).filter((flag) => (character.flags & STEXT.character[flag]) !== 0) })),
                });
            }),
        });
    };

    text(): string {
        return this.spans.map((span) => span.text()).join('');
    }
    flow(): readonly Character[] {
        return Array.dropRight(this.spans.flatMap(Struct.get('characters')), this.joined ? 1 : 0);
    }
}

const Structure = Schema.Array(Schema.Struct({ index: Schema.Int, bounds: Box, role: Schema.Option(Schema.Struct({ raw: Schema.String, standard: Schema.String })) }));

const Boundary = Schema.Struct({ position: Schema.Finite, uncertainty: Schema.Finite });

const Block = Schema.TaggedUnion({
    Text: { bounds: Box, justification: Justification, lines: Schema.Array(Line), structure: Structure },
    Image: { bounds: Box, structure: Structure },
    Vector: { bounds: Box, stroked: Schema.Boolean, rectangle: Schema.Boolean, continues: Schema.Boolean, highlight: Schema.Boolean, strikeout: Schema.Boolean, underline: Schema.Boolean, color: Color, structure: Structure },
    Grid: { columns: Schema.Array(Boundary), rows: Schema.Array(Boundary), structure: Structure },
});

const StextNode = Schema.TaggedUnion({
    page: { children: Schema.Array(Schema.Unknown) },
    struct: { idx: Schema.FiniteFromString, bbox: Bounds, raw: Schema.optionalKey(Schema.String), std: Schema.optionalKey(Schema.String), children: Schema.Array(Schema.Unknown) },
    block: { bbox: Bounds, justify: Schema.Literals(['unknown', 'left', 'center', 'right', 'full']).transform(Justification.literals), children: Schema.Array(StextLine) },
    image: { bbox: Bounds },
    vector: { bbox: Bounds, stroke: Bit, rectangle: Bit, continues: Bit, mark: Bit, s: Bit, u: Bit, argb: HexNumber },
    grid: { xpos: Positions, xuncertainty: Positions, ypos: Positions, yuncertainty: Positions },
});

class Matching extends Schema.Opaque<Matching>()(Schema.Struct({ ignoreCase: Schema.optionalKey(Schema.Boolean), ignoreDiacritics: Schema.optionalKey(Schema.Boolean) })) {}

class Layout extends Schema.Class<Layout, { readonly brand: unique symbol }>('Layout')({ blocks: Schema.Array(Block) }) {
    static readonly Block = Block;
    static readonly Quad = Quad;

    text(): string {
        return this.blocks
            .filter(Block.guards.Text)
            .map(({ lines }) => `${lines.map((line) => `${line.flow().map(Struct.get('text')).join('')}${line.joined ? '' : '\n'}`).join('')}\n`)
            .join('');
    }
    search(query: string | RegExp, { ignoreCase = false, ignoreDiacritics = false }: Matching = {}): readonly Array.NonEmptyReadonlyArray<Quad>[] {
        const marks = new RegExp(MARK, 'gu');
        const fold = (text: string) => (ignoreDiacritics ? text.normalize('NFD').replaceAll(marks, '') : text);
        const { source, flags } = Predicate.isRegExp(query) ? query : { source: fold(query).trim().split(SPACE).map(RegExp.escape).join(SPACE.source), flags: 'u' };
        const pattern = new RegExp(source, Array.dedupe([...flags, 'g', ...(ignoreCase ? ['i'] : [])]).join(''));
        return this.blocks.filter(Block.guards.Text).flatMap(({ lines }) => {
            const [, units] = Array.mapAccum(
                lines.flatMap((line) =>
                    Array.append(
                        Array.map(line.flow(), (character) => ({ text: fold(character.text), place: Option.some({ quad: character.quad, line, along: Quad.along(character.quad, line.baseline) }) })),
                        { text: line.joined ? '' : '\n', place: Option.none() },
                    ),
                ),
                0,
                (start, unit) => [start + unit.text.length, { ...unit, start, end: start + unit.text.length }] as const,
            );
            return Array.fromIterable(units.map(Struct.get('text')).join('').matchAll(pattern))
                .map((match) => Array.getSomes(units.filter(({ start, end }) => start < match.index + match[0].length && end > match.index).map(Struct.get('place'))))
                .filter((places) => Array.isArrayNonEmpty(places))
                .map((places) =>
                    Array.map(
                        Array.groupWith(places, (next, head) => next.line === head.line),
                        (group) => {
                            const ordered = Array.sortWith(group, Struct.get('along'), Order.Number);
                            const first = Array.headNonEmpty(ordered).quad;
                            const last = Array.lastNonEmpty(ordered).quad;
                            return { upperLeft: first.upperLeft, upperRight: last.upperRight, lowerLeft: first.lowerLeft, lowerRight: last.lowerRight };
                        },
                    ),
                );
        });
    }
}

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        direction: Schema.optionalKey(Direction),
        clipRect: Schema.optionalKey(Box),
        ...Record.fromIterableWith(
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
                'structured',
                'vectors',
                'lazyVectors',
                'fuzzyVectors',
                'segment',
                'tableHunt',
            ] as const,
            (flag) => [flag, Schema.optionalKey(Schema.Boolean)],
        ),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const node = (element: Element): Readonly<Record<string, unknown>> => ({
    ...Record.fromEntries(Array.map(Array.fromIterable(element.attributes), ({ name, value }) => [name, value] as const)),
    _tag: element.tagName,
    children: Array.map(Array.fromIterable(element.children), node),
});

const blocks = (nodes: readonly unknown[], structure: typeof Structure.Type, direction: Option.Option<Direction>): Effect.Effect<readonly (typeof Block.Type)[], Schema.SchemaError> =>
    Effect.forEach(nodes, (encoded) =>
        Effect.flatMap(
            Schema.decodeUnknownEffect(StextNode)(encoded),
            StextNode.match({
                page: ({ children }) => blocks(children, structure, direction),
                struct: ({ idx, bbox, raw, std, children }) => blocks(children, [...structure, { index: idx, bounds: bbox, role: Option.all({ raw: Option.fromUndefinedOr(raw), standard: Option.fromUndefinedOr(std) }) }], direction),
                block: ({ bbox, justify, children }) => Effect.succeed([Block.cases.Text.make({ bounds: bbox, justification: justify, lines: children.map((line) => Line.fromStext(line, direction)), structure })]),
                image: ({ bbox }) => Effect.succeed([Block.cases.Image.make({ bounds: bbox, structure })]),
                vector: ({ bbox, stroke, rectangle, continues, mark, s, u, argb }) => Effect.succeed([Block.cases.Vector.make({ bounds: bbox, stroked: stroke, rectangle, continues, highlight: mark, strikeout: s, underline: u, color: Color.of({ rgb: argb & 0xff_ff_ff, alpha: argb >>> 24 }), structure })]),
                grid: ({ xpos, xuncertainty, ypos, yuncertainty }) =>
                    Effect.succeed([
                        Block.cases.Grid.make({
                            columns: Array.zipWith(xpos, xuncertainty, (position, uncertainty) => ({ position, uncertainty })),
                            rows: Array.zipWith(ypos, yuncertainty, (position, uncertainty) => ({ position, uncertainty })),
                            structure,
                        }),
                    ]),
            }),
        ),
    ).pipe(Effect.map(Array.flatten));

const extract = Effect.fn('Text.extract')(function* (document: PDFDocument, index: number, { direction, clipRect, ...flags }: Options = {}) {
    const subject = `page ${index + 1} structured text`;
    const page = yield* Document.page(document, index);
    const buffer = yield* Document.acquire(() => new Buffer(), subject);
    const writer = yield* Document.acquire(() => new DocumentWriter(buffer, 'stext', { ...Record.mapKeys(flags, String.kebabCase), ...Record.getSomes({ 'clip-rect': Option.map(Option.fromUndefinedOr(clipRect), ({ minX, minY, maxX, maxY }) => [minX, minY, maxX, maxY].join(':')) }) }), subject);
    const device = yield* Document.acquire(() => writer.beginPage(page.getBounds()), subject);
    const xml = yield* Effect.try({
        try: () => {
            page.run(device, Matrix.identity);
            writer.endPage();
            writer.close();
            return buffer.asString();
        },
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, subject),
    });
    const pages = yield* Effect.try({
        try: () => Array.map(Array.fromIterable(new DOMParser({ onError: onWarningStopParsing }).parseFromString(xml, 'text/xml').getElementsByTagName('page')), node),
        catch: PdfError.of({ _tag: 'Malformed' }, subject),
    });
    return yield* blocks(pages, [], Option.fromUndefinedOr(direction)).pipe(
        Effect.map((decoded) => Layout.make({ blocks: decoded })),
        Effect.mapError(PdfError.of({ _tag: 'Malformed' }, subject)),
    );
}, Effect.scoped);

const search = (document: PDFDocument, query: string | RegExp, { pages, ...options }: Options & Matching & { readonly pages?: readonly number[] } = {}) =>
    Stream.fromIterable(pages ?? Document.indices(document)).pipe(
        Stream.mapEffect((index) => Effect.map(extract(document, index, Struct.omit(options, Struct.keys(Matching.fields))), (layout) => layout.search(query, Struct.pick(options, Struct.keys(Matching.fields))).map((quads) => ({ page: index, quads })))),
        Stream.flattenIterable,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Text = { Options, Layout, extract, search } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Text };
