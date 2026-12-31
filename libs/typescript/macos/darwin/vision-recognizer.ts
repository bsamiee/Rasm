import { sortByReadingOrder } from '@rasm/pdf/content/sort-by-reading-order';
import { PdfError } from '@rasm/pdf/errors';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import type { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Layer, Option, Result, Schema, String, Struct, Tuple, flow } from 'effect';
import type { RecognizedDocument } from '#/recognized-document';
import { Vision } from '#/vision';

// --- [TYPES] ---------------------------------------------------------------------------

type Word = typeof Recognition.Word.Type;
type Line = typeof Recognition.Line.Type;
type Block = Extract<typeof Recognition.Block.Type, { readonly _tag: 'Heading' | 'Paragraph' | 'List' | 'Table' }>;

const Options = Schema.Union([Schema.Struct({ request: Schema.Literal('Text'), level: Schema.optionalKey(Schema.Literals(['Accurate', 'Fast'])) }), Schema.Struct({ request: Schema.Literal('Documents') })])
    .mapMembers(Tuple.map(Schema.fieldsAssign({ words: Schema.String.pipe(Schema.Array, Schema.optionalKey) })))
    .pipe(Schema.toTaggedUnion('request'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecognition = Schema.decodeEffect(Recognition);

// --- [LINES]

const joinWords = (line: string, words: Array.NonEmptyReadonlyArray<Word>): Array.NonEmptyReadonlyArray<Word> =>
    Array.mapAccum(words, 0, (from, word, index) => {
        const start = line.indexOf(word.text, from);
        const end = start === -1 ? from : start + word.text.length;
        const next = words[index + 1];
        return [end, start !== -1 && next !== undefined && line.startsWith(next.text, end) ? { ...word, isJoined: true } : word];
    })[1];

const hasArea = ({ lowerLeft, lowerRight, upperLeft }: Quad) => {
    const area = Point.cross(Point.subtract(lowerRight, lowerLeft), Point.subtract(upperLeft, lowerLeft));
    return Number.isFinite(area) && area !== 0;
};

const toLines = (lines: readonly (typeof RecognizedDocument.Line.Type)[]): readonly Line[] =>
    lines.flatMap((line) => {
        const score = line.confidence ?? line.words.find((word) => word.confidence !== undefined)?.confidence;
        const token = ({ text, quad, confidence = score }: (typeof line.words)[number]): readonly Word[] => (quad !== undefined && confidence !== undefined && String.hasNonWhitespace(text) && hasArea(quad) ? [{ text, quad, confidence }] : []);
        const tokens = line.words.flatMap(token);
        const words = Array.isArrayNonEmpty(tokens) && tokens.length === line.words.length ? joinWords(line.text, tokens) : token(line);
        return score !== undefined && Array.isReadonlyArrayNonEmpty(words) ? [{ words, confidence: score }] : [];
    });

// --- [BLOCKS]

const wordsIn = (lines: readonly Line[]): readonly Word[] => lines.flatMap(Struct.get('words'));
const blockLines = Recognition.Block.matchOrElse({ List: ({ items }): readonly Line[] => items.flat(), Table: ({ cells }) => cells.flatMap(Struct.get('lines')) }, ({ lines }) => lines);
const placed = (block: Block, bounds?: Box) => {
    const lines = blockLines(block);
    const words = wordsIn(lines);
    return { block, lines, words, bounds: bounds ?? ('lines' in block ? Option.getOrUndefined(Box.fromPoints(words.flatMap(({ quad }) => quad.corners))) : undefined) };
};

const spelling = ({ text }: Word) => text.normalize();
const ownersOf = (blocks: readonly ReturnType<typeof placed>[]): ReadonlyMap<string, readonly Word[]> => Map.groupBy(blocks.flatMap(Struct.get('words')), spelling);
const withoutOwned = (lines: readonly Line[], owners: ReturnType<typeof ownersOf>): readonly Line[] =>
    lines.flatMap(({ words, confidence }) =>
        Array.groupWith(
            Array.map(words, (word) => ({ word, owned: owners.get(spelling(word))?.some((other) => other.quad.bounds.containsPoint(word.quad.center) && word.quad.bounds.containsPoint(other.quad.center)) ?? false })),
            (left, right) => left.owned === right.owned,
        ).flatMap((run) => (run[0].owned ? [] : [{ confidence, words: Array.map(run, Struct.get('word')) }])),
    );

const project = ({ text, title, paragraphs, lists, tables }: RecognizedDocument): readonly ReturnType<typeof placed>[] => {
    const structured = [
        ...Array.fromNullishOr(title).map(({ lines, bounds }) => placed({ _tag: 'Heading', level: 1, lines: toLines(lines) }, bounds)),
        ...lists.map(({ bounds, items }) => placed({ _tag: 'List', items: items.map(({ content }) => project(content).flatMap(Struct.get('lines'))) }, bounds)),
        ...tables.flatMap(({ bounds, cells }) => {
            const [retained, separate] = Array.partition(cells, ({ content, rows: [row, lastRow], columns: [column, lastColumn] }) => {
                const blocks = project(content);
                return content.bounds === undefined
                    ? Result.fail(blocks)
                    : Result.succeed({ row, column, rowSpan: lastRow - row + 1, columnSpan: lastColumn - column + 1, header: false, bounds: content.bounds, lines: blocks.flatMap(Struct.get('lines')) });
            });
            return [placed({ _tag: 'Table', cells: retained }, bounds), ...separate.flat()];
        }),
    ];
    const owners = ownersOf(structured);
    const paragraphsOf = (groups: readonly (readonly Line[])[]) => groups.filter((lines) => lines.length > 0).map((lines) => placed({ _tag: 'Paragraph', lines }));
    const paragraphBlocks = paragraphs.flatMap((paragraph) => {
        const lines = toLines(paragraph.lines);
        const unclaimed = withoutOwned(lines, owners);
        return paragraphsOf(wordsIn(unclaimed).length === wordsIn(lines).length ? [lines] : unclaimed.map(Array.of));
    });
    const claimed = [...structured, ...paragraphBlocks];
    const remainder = withoutOwned(toLines(text.lines), ownersOf(claimed));
    const [bounded, unbounded] = Array.partition([...claimed, ...paragraphsOf(structured.length === 0 ? [remainder] : remainder.map(Array.of))], (entry) => (entry.bounds === undefined ? Result.fail(entry) : Result.succeed({ ...entry, bounds: entry.bounds })));
    return [...sortByReadingOrder(bounded, { bounds: Struct.get('bounds'), text: ({ words }) => words.map(Struct.get('text')).join(' ') }), ...unbounded];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerNoDeps = (options: typeof Options.Type) =>
    Layer.effect(
        Recognizer,
        Vision.useSync((vision) => ({
            recognize: Effect.fn('Recognizer.recognize')((...[raster, { languages }]: Parameters<Recognizer['Service']['recognize']>) =>
                Options.match(options, {
                    Text: ({ request: _, ...settings }) => Effect.map(vision.recognizeText(raster, { languages, ...settings }), (lines): readonly Block[] => toLines(lines).map((line) => ({ _tag: 'Paragraph', lines: [line] }))),
                    Documents: ({ request: _, ...settings }) => Effect.map(vision.recognizeDocument(raster, { languages, minimumTextHeightFraction: 0, detectsData: false, detectsBarcodes: false, ...settings }), ({ documents }) => documents.flatMap((document) => project(document).map(Struct.get('block')))),
                }).pipe(
                    Effect.flatMap((blocks) => decodeRecognition({ ...Struct.omit(raster, ['data']), rotation: 0, blocks })),
                    Effect.mapError((cause) => PdfError.of({ _tag: cause._tag === 'PlatformError' && cause.reason._tag === 'BadArgument' ? 'Unsupported' : 'Failed', engine: 'vision' }, 'page recognition', cause)),
                ),
            ),
        })),
    );

const VisionRecognizer = { Options, layerNoDeps, layer: flow(layerNoDeps, Layer.provide(Vision.layer)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { VisionRecognizer };
