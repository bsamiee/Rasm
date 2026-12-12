import { PdfError } from '@rasm/pdf/errors';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import type { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Layer, Match, Option, Schema } from 'effect';
import { Vision } from '#/frameworks/vision';

// --- [TYPES] ---------------------------------------------------------------------------

type ImageLine = Effect.Success<ReturnType<Vision['Service']['recognizeText']>>[number];
type Container = Effect.Success<ReturnType<Vision['Service']['recognizeDocument']>>['documents'][number];
type Word = { readonly text: string; readonly quad: Quad; readonly confidence: number };
type Line = { readonly words: Array.NonEmptyReadonlyArray<Word>; readonly confidence: number };
type Block = typeof Recognition.Block.Encoded;
type Located = { readonly block: Block; readonly bounds: Box | undefined; readonly words: readonly Word[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'vision' } as const satisfies PdfError['reason'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const imageLines = (lines: readonly ImageLine[]): readonly Line[] =>
    lines.flatMap(({ text, words, quad, confidence }) => {
        const score = confidence ?? words.find((word) => word.confidence !== undefined)?.confidence;
        if (score === undefined) {
            return [];
        }
        const tokens = words.filter((word) => word.text.trim().length > 0).flatMap((word) => (word.quad === undefined ? [] : [{ text: word.text, quad: word.quad, confidence: word.confidence ?? score }]));
        if (Array.isReadonlyArrayNonEmpty(tokens) && tokens.length === words.length) {
            return [{ words: tokens, confidence: score }];
        }
        return text.trim().length > 0 && quad !== undefined ? [{ words: [{ text, quad, confidence: score }], confidence: score }] : [];
    });

const claimed = ({ text, quad }: Word, groups: ReadonlyMap<string, readonly Word[]>): boolean => groups.get(text.normalize())?.some((other) => other.quad.bounds.containsPoint(quad.center) && quad.bounds.containsPoint(other.quad.center)) ?? false;

const unclaimed = (lines: readonly Line[], owners: ReadonlyMap<string, readonly Word[]>): readonly Line[] =>
    lines.flatMap(({ words, confidence }) =>
        Array.groupWith(
            Array.map(words, (word) => ({ word, owned: claimed(word, owners) })),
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

const project = ({ text, title, paragraphs, lists, tables }: Container): readonly Located[] => {
    const headings: readonly Located[] =
        title === undefined
            ? []
            : (() => {
                  const lines = imageLines(title.lines);
                  return [{ block: { _tag: 'Heading', level: 1, lines }, bounds: title.bounds ?? lineBounds(lines), words: wordsIn(lines) }];
              })();
    const listed: readonly Located[] = lists.map(({ bounds, items }) => {
        const contents = items.map(({ content }) => project(content));
        return { block: { _tag: 'List', items: contents.map((item) => item.flatMap(({ block }) => blockLines(block))) }, bounds, words: contents.flatMap((item) => item.flatMap(({ words }) => words)) };
    });
    const tabulated: readonly Located[] = tables.flatMap(({ bounds, cells }) => {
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
    const owners = Map.groupBy(
        structured.flatMap(({ words }) => words),
        ({ text }) => text.normalize(),
    );
    const paragraphLines = paragraphs.map(({ lines }) => imageLines(lines));
    const supplemental = unclaimed(
        imageLines(text.lines),
        Map.groupBy(paragraphLines.flatMap(wordsIn), ({ text }) => text.normalize()),
    );
    const plain: readonly Located[] = [...paragraphLines, supplemental].flatMap((lines) => {
        const remainder = unclaimed(lines, owners);
        const groups = structured.length === 0 ? [remainder] : remainder.map((line) => [line]);
        return groups.filter(Array.isReadonlyArrayNonEmpty).map((kept) => ({ block: { _tag: 'Paragraph', lines: kept }, bounds: lineBounds(kept), words: wordsIn(kept) }));
    });
    return [...structured, ...plain].toSorted((left, right) => {
        return left.bounds === undefined ? Number(right.bounds !== undefined) : right.bounds === undefined ? -1 : left.bounds.minY - right.bounds.minY || left.bounds.minX - right.bounds.minX;
    });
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
                return yield* Schema.decodeEffect(Recognition)({ width: bitmap.width, height: bitmap.height, rotation: 0, blocks }).pipe(Effect.mapError(PdfError.from(ENGINE, 'page recognition')));
            }),
        })),
    ).pipe(
        Layer.provide(Vision.layer),
        Layer.catchTag('PlatformError', (error) => Effect.fail(PdfError.of(ENGINE, 'recognizer', error)).pipe((effect) => Layer.effect(Recognizer, effect))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { VisionRecognizer };
