import { PdfError } from '@rasm/pdf/errors';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import type { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Layer, Match, Option, Order, Schema, String } from 'effect';
import { Vision, visionLayer } from '#/frameworks/vision';

// --- [TYPES] ---------------------------------------------------------------------------

type Word = { readonly text: string; readonly quad: Quad; readonly confidence: number };
type Line = { readonly words: Array.NonEmptyReadonlyArray<Word>; readonly confidence: number };
type Block = typeof Recognition.Block.Encoded;
type Located = { readonly block: Block; readonly bounds: Box | undefined; readonly words: readonly Word[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'vision' } as const satisfies PdfError['reason'];
const READING = Order.combine(
    Order.mapInput(Order.Boolean, ({ bounds }: Located) => bounds === undefined),
    Order.mapInput(Option.makeOrder(Order.Struct({ minY: Order.Number, minX: Order.Number })), ({ bounds }: Located) => Option.fromUndefinedOr(bounds)),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecognition = Schema.decodeEffect(Recognition);

const imageLines = (lines: readonly Effect.Success<ReturnType<Vision['Service']['recognizeText']>>[number][]): readonly Line[] =>
    lines.flatMap(({ text, words, quad, confidence }) =>
        Option.fromUndefinedOr(confidence).pipe(
            Option.orElse(() => Array.findFirst(words, (word) => Option.fromUndefinedOr(word.confidence))),
            Option.flatMap((score) =>
                Option.liftPredicate(
                    words.flatMap((word) => (word.quad !== undefined && String.hasNonWhitespace(word.text) ? [{ text: word.text, quad: word.quad, confidence: word.confidence ?? score }] : [])),
                    Array.isArrayNonEmpty,
                ).pipe(
                    Option.filter((tokens) => tokens.length === words.length),
                    Option.orElse(() => (String.hasNonWhitespace(text) ? Option.map(Option.fromUndefinedOr(quad), (at) => Array.of({ text, quad: at, confidence: score })) : Option.none())),
                    Option.map((kept): Line => ({ words: kept, confidence: score })),
                ),
            ),
            Option.toArray,
        ),
    );

const ownersOf = (words: Iterable<Word>): ReadonlyMap<string, readonly Word[]> => Map.groupBy(words, ({ text }) => text.normalize());

const unclaimed = (lines: readonly Line[], owners: ReadonlyMap<string, readonly Word[]>): readonly Line[] =>
    lines.flatMap(({ words, confidence }) =>
        Array.groupWith(
            Array.map(words, (word) => ({ word, owned: owners.get(word.text.normalize())?.some((other) => other.quad.bounds.containsPoint(word.quad.center) && word.quad.bounds.containsPoint(other.quad.center)) ?? false })),
            (left, right) => left.owned === right.owned,
        ).flatMap((group) => (group[0].owned ? [] : [{ confidence, words: Array.map(group, ({ word }) => word) }])),
    );

const wordsIn = (lines: readonly Line[]): readonly Word[] => lines.flatMap(({ words }) => words);
const lineBounds = (lines: readonly Line[]): Box | undefined => Option.getOrUndefined(Box.unionAll(wordsIn(lines).map(({ quad }) => quad.bounds)));

const blockLines = (block: Block): readonly (typeof Recognition.Line.Encoded)[] =>
    Match.value(block).pipe(
        Match.tag('List', ({ items }) => items.flat()),
        Match.tag('Table', ({ cells }) => cells.flatMap(({ lines }) => lines)),
        Match.orElse(({ lines }) => lines),
    );

const project = ({ text, title, paragraphs, lists, tables }: Effect.Success<ReturnType<Vision['Service']['recognizeDocument']>>['documents'][number]): readonly Located[] => {
    const headings = Array.fromNullishOr(title).map(({ lines: raw, bounds }): Located => {
        const lines = imageLines(raw);
        return { block: { _tag: 'Heading', level: 1, lines }, bounds: bounds ?? lineBounds(lines), words: wordsIn(lines) };
    });
    const listed = lists.map(({ bounds, items }): Located => {
        const contents = items.map(({ content }) => project(content));
        return { block: { _tag: 'List', items: contents.map((item) => item.flatMap(({ block }) => blockLines(block))) }, bounds, words: contents.flatMap((item) => item.flatMap(({ words }) => words)) };
    });
    const tabulated = tables.flatMap(({ bounds, cells }): readonly Located[] => {
        const contents = cells.map(({ content, rows: [row, last], columns: [column, end] }) => {
            const blocks = project(content);
            return {
                blocks,
                cell: { row, column, rowSpan: last - row + 1, columnSpan: end - column + 1, header: false, bounds: content.bounds, lines: blocks.flatMap(({ block }) => blockLines(block)) },
            };
        });
        return [
            {
                block: { _tag: 'Table', cells: contents.flatMap(({ cell }) => (cell.bounds === undefined ? [] : [{ ...cell, bounds: cell.bounds }])) },
                bounds,
                words: contents.flatMap(({ blocks }) => blocks.flatMap(({ words }) => words)),
            },
            ...contents.flatMap(({ cell, blocks }) => (cell.bounds === undefined ? blocks : [])),
        ];
    });
    const structured = [...headings, ...listed, ...tabulated];
    const owners = ownersOf(structured.flatMap(({ words }) => words));
    const paragraphLines = paragraphs.map(({ lines }) => imageLines(lines));
    const plain = [...paragraphLines, unclaimed(imageLines(text.lines), ownersOf(paragraphLines.flatMap(wordsIn)))].flatMap((lines) => {
        const remainder = unclaimed(lines, owners);
        return (structured.length === 0 ? [remainder] : remainder.map((line) => [line])).filter(Array.isReadonlyArrayNonEmpty).map((kept): Located => ({ block: { _tag: 'Paragraph', lines: kept }, bounds: lineBounds(kept), words: wordsIn(kept) }));
    });
    return [...structured, ...plain].toSorted(READING);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const VisionRecognizer = (options: typeof Recognizer.VisionOptions.Type): Layer.Layer<Recognizer, PdfError> =>
    Layer.effect(
        Recognizer,
        Vision.useSync((vision) => ({
            recognize: Effect.fn('Recognizer.recognize')(function* (...[bitmap, { languages }]: Parameters<Recognizer['Service']['recognize']>) {
                const blocks = yield* Match.value(options).pipe(
                    Match.discriminatorsExhaustive('request')({
                        Text: ({ words = [], level = 'Accurate' }) => Effect.map(vision.recognizeText(bitmap, { languages, words, level }), (lines): readonly Block[] => imageLines(lines).map((line) => ({ _tag: 'Paragraph', lines: [line] }))),
                        Documents: ({ words = [] }) => Effect.map(vision.recognizeDocument(bitmap, { languages, words }), ({ documents }) => documents.flatMap((document) => project(document).map(({ block }) => block))),
                    }),
                    Effect.catchReason(
                        'PlatformError',
                        'BadArgument',
                        (_, error) => Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'page recognition', error)),
                        (_, error) => Effect.fail(PdfError.of(ENGINE, 'page recognition', error)),
                    ),
                );
                return yield* decodeRecognition({ width: bitmap.width, height: bitmap.height, rotation: 0, blocks }).pipe(Effect.mapError(PdfError.from(ENGINE, 'page recognition')));
            }),
        })),
    ).pipe(
        Layer.provide(visionLayer),
        Layer.catchTag('PlatformError', (error) => Effect.fail(PdfError.of(ENGINE, 'recognizer', error)).pipe((effect) => Layer.effect(Recognizer, effect))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { VisionRecognizer };
