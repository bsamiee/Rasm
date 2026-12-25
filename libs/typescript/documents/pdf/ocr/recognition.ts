import { BidiLevels } from '@rasm/typesetting/text/bidi-levels';
import { Span } from '@rasm/typesetting/text/span';
import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Transform } from '@rasm/vector/primitives/transform';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Array, Effect, Function, Option, Order, Record, Schema, Stream, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { Raster } from '#/content/raster';
import { TextLayout } from '#/content/text-layout';
import type { PdfDocument } from '#/document';
import type { PdfError } from '#/errors';
import { PdfObject } from '#/object';
import { Recognizer } from '#/ocr/recognizer';
import { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

const CODES = 2 ** 8;
const NAME = 'GlyphLess';
const COMPONENT = /^(?:uni(?<sequence>(?:[\dA-F]{4})+)|u(?<single>[\dA-F]{4,6}))$/v;
const CMAP = {
    head: ['/CIDInit /ProcSet findresource begin', '12 dict begin', 'begincmap', '/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def', '/CMapName /Adobe-Identity-UCS def', '/CMapType 2 def', '1 begincodespacerange', '<00> <ff>', 'endcodespacerange'],
    tail: ['endcmap', 'CMapName currentdict /CMap defineresource pop', 'end', 'end'],
    limit: 100,
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Glyphs = { readonly font: PDFObject; readonly glyphs: readonly string[] };

type Options = Omit<typeof Raster.Options.Type, 'transparent'> & Parameters<Recognizer['Service']['recognize']>[1];

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Extent = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

const Word = Schema.Struct({ text: Schema.NonEmptyString, quad: Quad, confidence: Unit, isJoined: Schema.optionalKey(Schema.Boolean) });

const Line = Schema.Struct({ words: Schema.NonEmptyArray(Word), confidence: Unit });

const Cell = Schema.Struct({ row: Schema.Natural, column: Schema.Natural, rowSpan: Extent, columnSpan: Extent, header: Schema.Boolean, bounds: Box, lines: Schema.Array(Line) });

const Block = Schema.TaggedUnion({
    Heading: { level: Schema.Literals([1, 2, 3, 4, 5, 6]), lines: Schema.Array(Line) },
    Paragraph: { lines: Schema.Array(Line) },
    Code: { lines: Schema.Array(Line) },
    Figure: { lines: Schema.Array(Line) },
    Artifact: { lines: Schema.Array(Line) },
    List: { items: Line.pipe(Schema.Array, Schema.Array) },
    Table: { cells: Schema.Array(Cell) },
    Formula: { latex: Schema.Option(Schema.String), lines: Schema.Array(Line) },
});

class Recognition extends Schema.Class<Recognition, { readonly brand: unique symbol }>('Recognition')({ ...Struct.omit(Raster.fields, ['data']), rotation: Page.Rotation, blocks: Schema.Array(Block) }) {
    static readonly Word = Word;
    static readonly Line = Line;
    static readonly Cell = Cell;
    static readonly Block = Block;

    static readonly of = Effect.fn('Recognition.of')((page: Page, { languages, ...options }: Options) => Effect.flatMap(Raster.render(page, options), (raster) => Recognizer.use((recognizer) => recognizer.recognize(raster, { languages }))));

    static readonly makeSearchable = (document: PdfDocument, { pages, ...options }: Options & { readonly pages?: readonly number[] }): Stream.Stream<{ readonly page: number; readonly wordCount: number }, PdfError, Recognizer> =>
        document
            .pages(
                Effect.fnUntraced(function* (page) {
                    const skipped = pages === undefined && (yield* TextLayout.of(page)).hasText;
                    return skipped ? [] : [{ page: page.index, wordCount: yield* Effect.flatMap(Recognition.of(page, options), (recognition) => recognition.write(page)) }];
                }),
                pages,
            )
            .pipe(Stream.flattenIterable);

    static readonly graphemes = (text: string): readonly { readonly text: string; readonly slot: number }[] => {
        const graphemes = Span.graphemes(text);
        const units = graphemes.flatMap((span) => Array.replicate(span, span.length));
        const visual = new Set(
            BidiLevels.of(text)
                .visual(Span.of(text))
                .values()
                .map((unit) => Array.getUnsafe(units, unit)),
        );
        const slots = new Map(visual.values().map((span, visualIndex) => [span, visualIndex] as const));
        return graphemes.map((span) => ({ text: span.slice(text), slot: slots.get(span) ?? -1 }));
    };

    get text(): string {
        return this.blocks
            .flatMap(passages)
            .map((lines) => `${lines.map((line) => `${line.words.map(({ text, isJoined }, index) => `${text}${isJoined === true || index === line.words.length - 1 ? '' : ' '}`).join('')}\n`).join('')}\n`)
            .join('');
    }

    get lines(): readonly (typeof Line.Type)[] {
        return this.blocks.flatMap(passages).flat();
    }

    get words(): readonly (typeof Word.Type)[] {
        return this.lines.flatMap(Struct.get('words'));
    }

    get pageTransform(): Transform {
        const inch = Length.of(1, 'in').to('pt');
        const scale = { x: inch / this.resolution.x, y: inch / this.resolution.y };
        return Transform.make({ a: scale.x, b: 0, c: 0, d: scale.y, e: this.x * scale.x, f: this.y * scale.y });
    }

    write(page: Page): Effect.Effect<number, PdfError> {
        return writeTextLayer(page, this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const passages = Block.matchOrElse({ List: ({ items }): readonly (readonly (typeof Line.Type)[])[] => items, Table: ({ cells }) => cells.map(Struct.get('lines')) }, ({ lines }) => [lines]);

// --- [TEXT_LAYER]

const hex = (value: number, digits: number): string => value.toString(16).padStart(digits, '0');

const glyphName = (text: string): string =>
    Array.fromIterable(text)
        .map((character) => `${character.length > 1 ? 'u' : 'uni'}${hex(character.codePointAt(0) ?? 0, 4).toUpperCase()}`)
        .join('_');

const glyphText = (name: string): Option.Option<string> =>
    Option.map(Option.all(name.split('_').map((part) => Option.fromNullishOr(COMPONENT.exec(part)?.groups))), (parts) =>
        parts
            .flatMap(({ sequence, single }) => [...(sequence?.match(/[\dA-F]{4}/gv) ?? []), ...Array.fromNullishOr(single)])
            .map((code) => String.fromCodePoint(Number.parseInt(code, 16)))
            .join(''),
    );

const findFonts = (pdf: PDFDocument, pages: readonly number[]): readonly Glyphs[] =>
    Array.dedupeWith(
        pages.flatMap((index) => PdfObject.entries(pdf.findPage(index).getInheritable('Resources')).flatMap(([category, resources]) => (category === 'Font' ? PdfObject.entries(resources).map(([, font]) => font) : []))),
        PdfObject.isSame,
    ).flatMap((font) => {
        const [start, ...names] = PdfObject.items(font.get('Encoding', 'Differences'));
        const ours = font.get('Name').asName() === NAME && start?.asNumber() === 0;
        return ours ? Option.toArray(Option.all(names.map((name) => glyphText(name.asName())))).map((glyphs) => ({ font, glyphs })) : [];
    });

const writeFont = (pdf: PDFDocument, font: Option.Option<PDFObject>, glyphs: readonly string[]): Glyphs => {
    const target = Option.getOrElse(font, () => {
        const box = { FontBBox: [0, 0, 1, 1] };
        return pdf.addObject({ Type: 'Font', Subtype: 'Type3', Name: NAME, ...box, FontMatrix: [1, 0, 0, 1, 0, 0], FontDescriptor: pdf.addObject({ Type: 'FontDescriptor', FontName: NAME, Flags: 4, ...box, ItalicAngle: 0, Ascent: 1, Descent: 0, CapHeight: 1, StemV: 0 }), Resources: {} });
    });
    const procedure = PdfObject.entries(target.get('CharProcs'))[0]?.[1] ?? pdf.addStream('1 0 d0', {});
    const names = glyphs.map(glyphName);
    const mapped = glyphs.map((glyph, code) => `<${hex(code, 2)}> <${Array.makeBy(glyph.length, (index) => hex(glyph.charCodeAt(index), 4)).join('')}>`);
    PdfObject.put(target, {
        CharProcs: Record.fromIterableWith(names, (name) => [name, procedure]),
        Encoding: { Type: 'Encoding', Differences: [0, ...names] },
        FirstChar: 0,
        LastChar: glyphs.length - 1,
        Widths: glyphs.map(() => 1),
        ToUnicode: pdf.addStream([...CMAP.head, ...Array.chunksOf(mapped, CMAP.limit).flatMap((chunk) => [`${chunk.length} beginbfchar`, ...chunk, 'endbfchar']), ...CMAP.tail].join('\n'), {}),
    });
    return { font: target, glyphs };
};

const allocateFonts = (pdf: PDFDocument, fonts: readonly Glyphs[], requiredGlyphs: ReadonlySet<string>): readonly Glyphs[] => {
    const missing = Array.fromIterable(requiredGlyphs.difference(new Set(fonts.flatMap(Struct.get('glyphs')))));
    const last = fonts.at(-1);
    const [extending, rest] = Array.splitAt(missing, last === undefined ? 0 : CODES - last.glyphs.length);
    return [
        ...fonts.slice(0, -1),
        ...Array.fromNullishOr(last).map((unfilledFont) => (extending.length > 0 ? writeFont(pdf, Option.some(unfilledFont.font), [...unfilledFont.glyphs, ...extending]) : unfilledFont)),
        ...(rest.length > 0 ? Array.chunksOf(rest, CODES).map((glyphs) => writeFont(pdf, Option.none(), glyphs)) : []),
    ];
};

const writeTextLayer = Effect.fn('Recognition.write')(function* (page: Page, recognition: Recognition) {
    const { words } = yield* TextLayout.of(page);
    const existing = SpatialIndex.of(
        words.flatMap(({ characters }) => characters.map(({ quad }) => quad.bounds)),
        Function.identity,
    );
    const { user } = page;
    const { pageTransform } = recognition;
    const lines = recognition.lines.map((line) =>
        line.words.flatMap(({ text, quad, isJoined = false }) => {
            const corners = Record.map(Struct.pick(quad, Struct.keys(Quad.fields)), (corner) => pageTransform.apply(corner));
            const { bounds } = Quad.make(corners);
            const covered = bounds.isEmpty || existing.collides(bounds, (other) => Option.exists(bounds.intersect(other), ({ area }) => area > 0));
            const glyphs = Array.sortWith(Recognition.graphemes(text), Struct.get('slot'), Order.Number).map(Struct.get('text'));
            return covered || glyphs.length === 0 ? [] : [{ glyphs, isJoined, corners: Record.map(corners, (corner) => user.apply(corner)) }];
        }),
    );
    const count = lines.flat().length;
    yield* count === 0
        ? Effect.void
        : page.paint((register, pdf) => {
              const requiredGlyphs = new Set([...lines.flat().flatMap(Struct.get('glyphs')), ...(lines.some((line) => line.length > 1) ? [' '] : [])]);
              const fonts = allocateFonts(pdf, findFonts(pdf, page.document.indices), requiredGlyphs).filter(({ glyphs }) => glyphs.some((glyph) => requiredGlyphs.has(glyph)));
              const codes = new Map(
                  fonts.flatMap(({ font, glyphs }) => {
                      const resource = register('Font', font);
                      return glyphs.map((glyph, code) => [glyph, { resource, code }] as const);
                  }),
              );
              const show = (glyphs: readonly string[], size: number): readonly string[] => {
                  const runs = glyphs.flatMap((glyph) => Array.fromNullishOr(codes.get(glyph)));
                  return Array.isReadonlyArrayNonEmpty(runs) ? Array.groupWith(runs, (next, head) => next.resource === head.resource).map((run) => `/${run[0].resource} ${PdfObject.operands([size])} Tf <${run.map(({ code }) => hex(code, 2)).join('')}> Tj`) : [];
              };
              const operators = lines.flatMap((line) =>
                  line.flatMap(({ glyphs, isJoined, corners: { upperLeft, lowerLeft, lowerRight } }, index) => {
                      const width = Point.distance(lowerLeft, lowerRight);
                      const size = Point.distance(lowerLeft, upperLeft);
                      const baseline = Point.scale(Point.subtract(lowerRight, lowerLeft), 1 / width);
                      const ascent = Point.scale(Point.subtract(upperLeft, lowerLeft), 1 / size);
                      const gap = (isJoined ? [] : Array.fromNullishOr(line[index + 1])).map(({ corners }) => Math.max(Point.dot(Point.subtract(corners.lowerLeft, lowerRight), baseline), 0));
                      return [`${PdfObject.operands([baseline, ascent, lowerLeft].flatMap(Point.toTuple))} Tm`, `${PdfObject.operands([(100 * width) / (glyphs.length * size)])} Tz`, ...show(glyphs, size), ...gap.flatMap((distance) => [`${PdfObject.operands([(100 * distance) / size])} Tz`, ...show([' '], size)])];
                  }),
              );
              return ['3 Tr', 'BT', ...operators, 'ET'].join('\n');
          });
    return count;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recognition };
