import { inReadingOrder } from '@rasm/pdf/content/reading-order';
import { PdfError } from '@rasm/pdf/errors';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import type { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Layer, Match, Option, Schema, String, Struct, flow } from 'effect';
import { Vision } from '#/vision';

// --- [VALUES] --------------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'vision' } as const satisfies PdfError['reason'];

// --- [TYPES] ---------------------------------------------------------------------------

type Word = { readonly text: string; readonly quad: Quad; readonly confidence: number; readonly joined?: boolean };
type Line = { readonly words: Array.NonEmptyReadonlyArray<Word>; readonly confidence: number };
type Block = typeof Recognition.Block.Encoded;
type PlacedBlock = { readonly block: Block; readonly bounds: Box | undefined; readonly words: readonly Word[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecognition = Schema.decodeEffect(Recognition);

const joinWords = (line: string, words: Array.NonEmptyReadonlyArray<Word>): Array.NonEmptyReadonlyArray<Word> =>
    Array.mapAccum(words, 0, (from, word, at) => {
        const end = Math.max(line.indexOf(word.text, from), from) + word.text.length;
        const next = words[at + 1];
        return [end, next !== undefined && line.startsWith(next.text, end) ? { ...word, joined: true } : word];
    })[1];

const toLines = (lines: readonly Effect.Success<ReturnType<Vision['Service']['recognizeText']>>[number][]): readonly Line[] =>
    lines.flatMap(({ text, words, quad, confidence }) =>
        Option.fromUndefinedOr(confidence).pipe(
            Option.orElse(() => Array.findFirst(words, (word) => Option.fromUndefinedOr(word.confidence))),
            Option.flatMap((score) =>
                Option.liftPredicate(
                    words.flatMap((word) => (word.quad !== undefined && String.hasNonWhitespace(word.text) ? [{ text: word.text, quad: word.quad, confidence: word.confidence ?? score }] : [])),
                    Array.isArrayNonEmpty,
                ).pipe(
                    Option.filter((tokens) => tokens.length === words.length),
                    Option.map((tokens) => joinWords(text, tokens)),
                    Option.orElse(() => (String.hasNonWhitespace(text) ? Option.map(Option.fromUndefinedOr(quad), (at) => Array.of({ text, quad: at, confidence: score })) : Option.none())),
                    Option.map((kept): Line => ({ words: kept, confidence: score })),
                ),
            ),
            Option.toArray,
        ),
    );

const ownersOf = (words: Iterable<Word>): ReadonlyMap<string, readonly Word[]> => Map.groupBy(words, ({ text }) => text.normalize());

const withoutOwned = (lines: readonly Line[], owners: ReadonlyMap<string, readonly Word[]>): readonly Line[] =>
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

const project = ({ text, title, paragraphs, lists, tables }: Effect.Success<ReturnType<Vision['Service']['recognizeDocument']>>['documents'][number]): readonly PlacedBlock[] => {
    const headings = Array.fromNullishOr(title).map(({ lines: raw, bounds }): PlacedBlock => {
        const lines = toLines(raw);
        return { block: { _tag: 'Heading', level: 1, lines }, bounds: bounds ?? lineBounds(lines), words: wordsIn(lines) };
    });
    const listed = lists.map(({ bounds, items }): PlacedBlock => {
        const contents = items.map(({ content }) => project(content));
        return { block: { _tag: 'List', items: contents.map((item) => item.flatMap(({ block }) => blockLines(block))) }, bounds, words: contents.flatMap((item) => item.flatMap(({ words }) => words)) };
    });
    const tabulated = tables.flatMap(({ bounds, cells }): readonly PlacedBlock[] => {
        const contents = cells.map(({ content, rows: [row, last], columns: [column, end] }) => {
            const blocks = project(content);
            return { blocks, cell: { row, column, rowSpan: last - row + 1, columnSpan: end - column + 1, header: false, bounds: content.bounds, lines: blocks.flatMap(({ block }) => blockLines(block)) } };
        });
        return [
            { block: { _tag: 'Table', cells: contents.flatMap(({ cell }) => (cell.bounds === undefined ? [] : [{ ...cell, bounds: cell.bounds }])) }, bounds, words: contents.flatMap(({ blocks }) => blocks.flatMap(({ words }) => words)) },
            ...contents.flatMap(({ cell, blocks }) => (cell.bounds === undefined ? blocks : [])),
        ];
    });
    const structured = [...headings, ...listed, ...tabulated];
    const owners = ownersOf(structured.flatMap(({ words }) => words));
    const written = paragraphs.map(({ lines }) => toLines(lines));
    const paragraph = (lines: readonly Line[]): readonly PlacedBlock[] => (Array.isReadonlyArrayNonEmpty(lines) ? [{ block: { _tag: 'Paragraph', lines }, bounds: lineBounds(lines), words: wordsIn(lines) }] : []);
    const apart = (lines: readonly Line[]) => lines.flatMap((line) => paragraph([line]));
    const whole = written.flatMap((lines) => {
        const remainder = withoutOwned(lines, owners);
        return wordsIn(remainder).length === wordsIn(lines).length ? paragraph(remainder) : apart(remainder);
    });
    const loose = withoutOwned(withoutOwned(toLines(text.lines), ownersOf(written.flatMap(wordsIn))), owners);
    const located = [...structured, ...whole, ...(structured.length === 0 ? paragraph(loose) : apart(loose))];
    const placed = located.flatMap(({ bounds, ...held }) => (bounds === undefined ? [] : [{ ...held, bounds }]));
    return [...inReadingOrder(placed, { bounds: ({ bounds }) => bounds, text: ({ words }) => words.map(Struct.get('text')).join(' ') }), ...located.filter(({ bounds }) => bounds === undefined)];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerNoDeps = (options: typeof Recognizer.VisionOptions.Type) =>
    Layer.effect(
        Recognizer,
        Vision.useSync((vision) => ({
            recognize: Effect.fn('Recognizer.recognize')(function* (...[raster, { languages }]: Parameters<Recognizer['Service']['recognize']>) {
                const blocks = yield* Match.value(options).pipe(
                    Match.discriminatorsExhaustive('request')({
                        Text: ({ request: _, ...settings }) => Effect.map(vision.recognizeText(raster, { languages, ...settings }), (lines): readonly Block[] => toLines(lines).map((line) => ({ _tag: 'Paragraph', lines: [line] }))),
                        Documents: ({ request: _, ...settings }) => Effect.map(vision.recognizeDocument(raster, { languages, minimumTextHeightFraction: 0, ...settings }), ({ documents }) => documents.flatMap((document) => project(document).map(({ block }) => block))),
                    }),
                    Effect.catchReason(
                        'PlatformError',
                        'BadArgument',
                        (_, error) => Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'page recognition', error)),
                        (_, error) => Effect.fail(PdfError.of(ENGINE, 'page recognition', error)),
                    ),
                );
                return yield* decodeRecognition({ ...Struct.omit(raster, ['data']), rotation: 0, blocks }).pipe(Effect.mapError(PdfError.from(ENGINE, 'page recognition')));
            }),
        })),
    );

const VisionRecognizer = { layerNoDeps, layer: flow(layerNoDeps, Layer.provide(Vision.layer)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { VisionRecognizer };
