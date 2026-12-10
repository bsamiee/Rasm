import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Preflight } from '@rasm/pdf/conformance/preflight';
import { Standard } from '@rasm/pdf/conformance/standard';
import { Validation } from '@rasm/pdf/conformance/validation';
import { Raster } from '@rasm/pdf/content/raster';
import { Text } from '@rasm/pdf/content/text';
import { Typesetting } from '@rasm/pdf/conversion/typesetting.node';
import { Document } from '@rasm/pdf/document';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { Structure } from '@rasm/pdf/interchange/structure';
import { PaddleEngine } from '@rasm/pdf/ocr/paddle-engine';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { TextLayer } from '@rasm/pdf/ocr/text-layer';
import { Imposition } from '@rasm/pdf/prepress/imposition';
import { Marks } from '@rasm/pdf/prepress/marks';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, DateTime, Effect, Number, Option, Result, Schema } from 'effect';
import createKuraModule from 'kura-pdf-wasm/engine/kura.js';
import type { DocumentBlock, DocumentItem, DocumentOptions, PaddleOptions, QuarterTurn, RecognitionResult, TableCell } from 'ppu-paddle-ocr';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRIM_SIDE = Schema.Int.check(Schema.isBetween({ minimum: 40, maximum: 200 }));
const SHEET_MULTIPLIER = Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 5 }));
const SMALL_GAP = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 12 }));
const DECODER = new TextDecoder('latin1');

// --- [OPERATIONS] ----------------------------------------------------------------------

const paddleModuleRoot = dirname(createRequire(import.meta.url).resolve('ppu-paddle-ocr'));

const loadPaddlePatchModules = Effect.promise(async () => {
    const assemble: {
        readonly fillCells: (slots: readonly { readonly row: number; readonly column: number; readonly rowSpan: number; readonly columnSpan: number; readonly header: boolean; readonly box: { readonly x: number; readonly y: number; readonly width: number; readonly height: number } }[], items: readonly DocumentItem[]) => readonly TableCell[];
        readonly moveBlock: (block: DocumentBlock, move: (box: { readonly x: number; readonly y: number; readonly width: number; readonly height: number }) => { readonly x: number; readonly y: number; readonly width: number; readonly height: number }) => DocumentBlock;
    } = await import(pathToFileURL(join(paddleModuleRoot, 'core/document/assemble.js')).href);
    const scriptChoice: {
        readonly readWithScripts: (
            canvas: unknown,
            items: readonly RecognitionResult[],
            readers: readonly { readonly read: (canvas: unknown, boxes: readonly RecognitionResult['box'][], hooks: unknown) => Promise<RecognitionResult[]>; readonly characters: readonly string[] }[],
            dictionary: readonly string[],
            hooks: unknown,
        ) => Promise<RecognitionResult[]>;
    } = await import(pathToFileURL(join(paddleModuleRoot, 'core/document/script-choice.js')).href);
    return { ...assemble, ...scriptChoice };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Imposition fitting, folding bijections, schemes, and paper lookup', () => {
    it.prop(
        'satisfies geometric fit bounds, waste identity, and rotation dominance in Imposition.fit',
        { trimW: TRIM_SIDE, trimH: TRIM_SIDE, mulW: SHEET_MULTIPLIER, mulH: SHEET_MULTIPLIER, bleed: SMALL_GAP, gutter: SMALL_GAP, margin: SMALL_GAP },
        ({ trimW, trimH, mulW, mulH, bleed, gutter, margin }) => {
            const trim = { width: trimW, height: trimH };
            const sheet = { width: trimW * mulW + 2 * margin + mulW * (2 * bleed + gutter) + 20, height: trimH * mulH + 2 * margin + mulH * (2 * bleed + gutter) + 20 };
            const fitted = Result.getOrThrow(Imposition.fit(trim, sheet, { bleed, gutter, margin, rotate: true }));
            const unrotated = Result.getOrThrow(Imposition.fit(trim, sheet, { bleed, gutter, margin, rotate: false }));

            assert.isAtLeast(fitted.columns * fitted.rows, unrotated.columns * unrotated.rows);
            const expectedWaste = 1 - (fitted.columns * fitted.rows * trim.width * trim.height) / (sheet.width * sheet.height);
            assert.closeTo(fitted.waste, expectedWaste, 1e-12);

            const [slotW, slotH] = fitted.rotated ? [trim.height, trim.width] : [trim.width, trim.height];
            assert.isAtMost(fitted.columns * (slotW + 2 * bleed) + (fitted.columns - 1) * gutter, sheet.width - 2 * margin + 1e-9);
            assert.isAtMost(fitted.rows * (slotH + 2 * bleed) + (fitted.rows - 1) * gutter, sheet.height - 2 * margin + 1e-9);
        },
        { arbitrary: { seed: 501 } },
    );

    it('rejects trims exceeding printable area in Imposition.fit', () => {
        const refused = Imposition.fit({ width: 500, height: 500 }, { width: 400, height: 400 }, { bleed: 0, gutter: 0, margin: 0 });
        assert.isTrue(Result.isFailure(refused));
    });

    it.for([
        { label: '4pp (2x1)', pages: 4, columns: 2, rows: 1 },
        { label: '8pp (2x2)', pages: 8, columns: 2, rows: 2 },
        { label: '16pp (4x2)', pages: 16, columns: 4, rows: 2 },
        { label: '32pp (4x4)', pages: 32, columns: 4, rows: 4 },
        { label: '11pp padded into 16pp (4x2)', pages: 11, columns: 4, rows: 2 },
    ])('produces an exact page bijection and blank count for folded $label signatures in Imposition.plan', ({ pages, columns, rows }) => {
        const layout = Imposition.Fit.make({ columns, rows, rotated: false, waste: 0 });
        const planned = Result.getOrThrow(Imposition.plan(pages, layout, 'Folded'));

        assert.strictEqual(planned.perSignature, columns * rows * 2);
        assert.strictEqual(planned.blanks, planned.signatures * planned.perSignature - pages);

        const allCells = planned.order.flat();
        const presentPages = allCells.flatMap(({ page }) => Option.toArray(page)).toSorted((a, b) => a - b);
        assert.deepStrictEqual(
            presentPages,
            Array.makeBy(pages, (index) => index),
        );
        assert.strictEqual(allCells.filter(({ side }) => side === 'Front').length, allCells.filter(({ side }) => side === 'Back').length);
    });

    it('refuses non-power-of-2 or single-column layouts under Folded in Imposition.plan', () => {
        const odd = Imposition.Fit.make({ columns: 3, rows: 2, rotated: false, waste: 0 });
        const single = Imposition.Fit.make({ columns: 1, rows: 2, rotated: false, waste: 0 });
        assert.isTrue(Result.isFailure(Imposition.plan(6, odd, 'Folded')));
        assert.isTrue(Result.isFailure(Imposition.plan(4, single, 'Folded')));
        assert.isTrue(Result.isSuccess(Imposition.plan(6, odd, 'Flat')));
    });

    it.effect(
        'imposes StepAndRepeat, NUp Folded, and Booklet with creep onto physical sheets',
        Effect.fnUntraced(function* () {
            const fourPages = yield* Fixtures.buildPdf([
                { width: 200, height: 300, lines: [{ text: 'PageOne', x: 20, y: 150 }] },
                { width: 200, height: 300, lines: [{ text: 'PageTwo', x: 20, y: 150 }] },
                { width: 200, height: 300, lines: [{ text: 'PageThree', x: 20, y: 150 }] },
                { width: 200, height: 300, lines: [{ text: 'PageFour', x: 20, y: 150 }] },
            ]);
            const spacing = Imposition.Spacing.make({ bleed: 0, gutter: 0, margin: 0 });

            const repeated = yield* Imposition.impose(fourPages, {
                sheet: { width: 500, height: 700 },
                spacing,
                scheme: Imposition.Scheme.cases.StepAndRepeat.make({
                    page: 0,
                    layout: Imposition.Fit.make({ columns: 2, rows: 2, rotated: false, waste: 0 }),
                }),
            });
            const repeatText = yield* Document.open(repeated).pipe(
                Effect.flatMap((doc) => Text.extract({ document: doc, index: 0 }).pipe(Effect.map((layout) => ({ pages: doc.countPages(), hits: layout.search('PageOne').length })))),
                Effect.scoped,
            );
            assert.deepStrictEqual(repeatText, { pages: 1, hits: 4 });

            const booklet = yield* Imposition.impose(fourPages, {
                sheet: { width: 500, height: 400 },
                spacing,
                scheme: Imposition.Scheme.cases.Booklet.make({ creep: 1.5 }),
            });
            const bookletSheets = yield* Document.open(booklet).pipe(
                Effect.flatMap((doc) => Effect.forEach(Document.indices(doc), (index) => Text.extract({ document: doc, index }).pipe(Effect.map((layout) => layout.text())))),
                Effect.scoped,
            );
            assert.strictEqual(bookletSheets.length, 2);
            assert.include(bookletSheets[0] ?? '', 'PageOne');
            assert.include(bookletSheets[0] ?? '', 'PageFour');
            assert.include(bookletSheets[1] ?? '', 'PageTwo');
            assert.include(bookletSheets[1] ?? '', 'PageThree');
        }),
    );

    it('identifies ISO paper sizes within tolerance and computes exact sheet gram weight', () => {
        const a4 = { width: 595.28, height: 841.89 };
        const found = Imposition.paper.find(a4, 1);
        assert.isTrue(Option.isSome(found));
        assert.strictEqual(Option.map(found, ({ size }) => size.name).pipe(Option.getOrUndefined), 'A4');
        assertNone(Imposition.paper.find({ width: 500, height: 700 }, 1));
        assert.closeTo(Imposition.paper.weight(a4, 80), 4.99, 0.05);
    });
});

describe('Marks registration color space and Artifact tagging', () => {
    it.effect(
        'rejects missing TrimBox without bleed and writes TrimBox, BleedBox, /CSReg /All, and /Artifact marks with bleed',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.singlePage('Prepress card', { width: 250, height: 180 });
            const missingErr = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Marks.add(doc, { cropMarks: true })),
                Effect.scoped,
                Effect.flip,
            );
            assert.strictEqual(missingErr.reason._tag, 'Missing');

            const marked = yield* Document.open(bytes).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        doc.getTrailer().get('Root').put('MarkInfo', { Marked: true });
                    }),
                ),
                Effect.tap((doc) => Marks.add(doc, { bleed: 9, cropMarks: true, registrationMarks: true })),
                Effect.map((doc) => {
                    const page = doc.findPage(0);
                    const csReg = page.get('Resources', 'ColorSpace', 'CSReg');
                    const contents = page.get('Contents');
                    const opsText = Array.makeBy(contents.length, (index) => DECODER.decode(contents.get(index).readStream().asUint8Array())).join('\n');
                    return {
                        hasTrim: !page.get('TrimBox').isNull(),
                        hasBleed: !page.get('BleedBox').isNull(),
                        csMethod: csReg.get(0).asName(),
                        csColorant: csReg.get(1).asName(),
                        opsText,
                    };
                }),
                Effect.scoped,
            );
            assert.isTrue(marked.hasTrim);
            assert.isTrue(marked.hasBleed);
            assert.strictEqual(marked.csMethod, 'Separation');
            assert.strictEqual(marked.csColorant, 'All');
            assert.include(marked.opsText, '/Artifact');
        }),
    );
});

describe('Standard bijection, Kura WASM patch guard, Preflight, and Validation', () => {
    it('bijectively round-trips all 26 ISO standards through Standard.claim and Standard.of and derives extension schemas', () => {
        const at = DateTime.makeUnsafe('2026-06-01T00:00:00Z');
        assert.strictEqual(Standard.literals.length, 26);
        Standard.literals.forEach((standard) => {
            const claim = Standard.claim(standard, at);
            assertSome(Standard.of(claim), standard);
        });
        assert.strictEqual(Standard.designation('2b'), 'PDF/A-2b');
        assert.strictEqual(Standard.designation('x1a'), 'PDF/X-1a:2003');
        assert.strictEqual(Standard.designation('ua1'), 'PDF/UA-1');
        assert.strictEqual(Standard.designation('ua2'), 'PDF/UA-2');

        const ext = Standard.extensions(['2b', 'ua1']);
        assert.strictEqual(ext.length, 1);
        assert.strictEqual(ext[0]?.prefix, 'pdfuaid');
        assert.deepStrictEqual(Standard.extensions(['2b']), []);
        assert.deepStrictEqual(Standard.extensions(['4', 'ua2']), []);
    });

    it.effect(
        'exposes convert, verifyPassword, and version on patched kura-pdf-wasm/engine/kura.js and converts/validates PDF/A-2b',
        Effect.fnUntraced(function* () {
            const engine = yield* Effect.promise(() => createKuraModule());
            const version = engine.version();
            assert.isAbove(version.length, 0);

            const plain = yield* Fixtures.singlePage('Archive candidate');
            const locked = yield* Encryption.protect(plain, { userPassword: 'open-me', ownerPassword: 'own-me' });
            assert.isTrue(engine.verifyPassword(locked, 'open-me'));
            assert.isFalse(engine.verifyPassword(locked, 'wrong-pw'));

            const converted = yield* Kura.use((kura) => kura.convert(plain, Option.some('2b'))).pipe(Effect.provide(Kura.layerWasm));
            const checked = yield* Kura.use((kura) => kura.check(converted.pdf, Option.some('2b'))).pipe(Effect.provide(Kura.layerWasm));
            assert.isTrue(checked.compliant);

            const validated = yield* Validation.validate(converted.pdf, '2b').pipe(Effect.provide(Kura.layerWasm));
            assert.isTrue(validated.compliant);
        }),
    );

    it.effect(
        'maps Kura error codes cleanly to PdfError reasons and filters Preflight reports by page',
        Effect.fnUntraced(function* () {
            const rejectedEngine = (errorCode: string, suggestedLevel?: string) =>
                Kura.make(() => Effect.succeed({ ok: false, errorCode, error: errorCode, ...(suggestedLevel === undefined ? {} : { suggestedLevel }) }));

            const malformed = yield* rejectedEngine('PARSE_ERROR').check(new Uint8Array(), Option.some('2b')).pipe(Effect.flip);
            assert.strictEqual(malformed.reason._tag, 'Malformed');

            const pwRequired = yield* rejectedEngine('PASSWORD_REQUIRED').check(new Uint8Array(), Option.some('2b')).pipe(Effect.flip);
            assert.strictEqual(pwRequired.reason._tag, 'PasswordRequired');

            const pwRejected = yield* rejectedEngine('PASSWORD_REQUIRED').check(new Uint8Array(), Option.some('2b'), { password: 'bad' }).pipe(Effect.flip);
            assert.strictEqual(pwRejected.reason._tag, 'PasswordRejected');

            const nonconforming = yield* rejectedEngine('NOT_PDFA', '2b').check(new Uint8Array(), Option.some('1b')).pipe(Effect.flip);
            assert.strictEqual(nonconforming.reason._tag, 'Nonconforming');
            assert.strictEqual(nonconforming.reason.suggested, '2b');

            const preflightLayer = Layer.succeed(
                Kura,
                Kura.make(() =>
                    Effect.succeed({
                        ok: true,
                        compliant: false,
                        issues: [
                            { code: 'P1_WARN', detail: 'Page 1 warning', severity: 2, pages: [1] },
                            { code: 'P2_ERR', detail: 'Page 2 error', severity: 3, pages: [2] },
                        ],
                        analysis: [{ code: 'DOC_INFO', detail: 'Doc info', severity: 1, pages: [] }],
                    }),
                ),
            );
            const profile = Preflight.Profile.make({ 'kura-profile': 1, name: 'Test' });
            const page0Report = yield* Preflight.run(new Uint8Array(), profile, { pages: [0] }).pipe(Effect.provide(preflightLayer));
            assert.isTrue(page0Report.passed());
            assert.deepStrictEqual(page0Report.summary(), { Info: 1, Warn: 1, Error: 0 });

            const fullReport = yield* Preflight.run(new Uint8Array(), profile).pipe(Effect.provide(preflightLayer));
            assert.isFalse(fullReport.passed());
            assert.deepStrictEqual(fullReport.summary(), { Info: 1, Warn: 1, Error: 1 });
        }),
    );
});

describe('Recognition graphemes, TextLayer >256 Type 3 pagination, PaddleEngine, and ppu-paddle-ocr patch guard', () => {
    it('computes visual slots in Recognition.graphemes across LTR, RTL Arabic, and ZWJ emoji clusters', () => {
        const ltr = Recognition.graphemes('ABC');
        assert.deepStrictEqual(ltr, [
            { text: 'A', slot: 0 },
            { text: 'B', slot: 1 },
            { text: 'C', slot: 2 },
        ]);

        const rtl = Recognition.graphemes('ابج');
        assert.deepStrictEqual(rtl, [
            { text: 'ا', slot: 2 },
            { text: 'ب', slot: 1 },
            { text: 'ج', slot: 0 },
        ]);

        const emoji = Recognition.graphemes('A👩‍👩‍👧B');
        assert.strictEqual(emoji.length, 3);
        assert.strictEqual(emoji[1]?.text, '👩‍👩‍👧');
    });

    it.effect(
        'writes invisible 3 Tr text layer and paginates >256 distinct BMP and astral glyphs across multiple Type 3 fonts',
        Effect.fnUntraced(function* () {
            const blank = yield* Fixtures.buildPdf([{ width: 600, height: 600 }]);
            const bmpGlyphs = Array.makeBy(262, (index) => String.fromCodePoint(0x0100 + index));
            const astralGlyph = String.fromCodePoint(0x1f600);
            const allGlyphs = [...bmpGlyphs, astralGlyph];
            const chunks = Array.chunksOf(allGlyphs, 20).map((chunk) => chunk.join(''));

            const recognition = Recognition.make({
                width: 600,
                height: 600,
                rotation: 0,
                blocks: [
                    Recognition.Block.cases.Paragraph.make({
                        lines: chunks.map((wordText, row) =>
                            Recognition.Line.make({
                                confidence: 0.99,
                                words: [
                                    Recognition.Word.make({
                                        text: wordText,
                                        quad: Quad.fromBox(Box.make({ x: 20, y: 20 + row * 28, width: 520, height: 16 })),
                                        confidence: 0.99,
                                    }),
                                ],
                            }),
                        ),
                    }),
                ],
            });

            const outcome = yield* Document.open(blank).pipe(
                Effect.flatMap((doc) =>
                    TextLayer.write(doc, 0, { recognition, resolution: 72 }).pipe(
                        Effect.flatMap(({ words }) =>
                            Text.extract({ document: doc, index: 0 }).pipe(
                                Effect.map((layout) => {
                                    const fontDict = doc.findPage(0).get('Resources', 'Font');
                                    const fontNames: string[] = [];
                                    fontDict.forEach((_, key) => {
                                        fontNames.push(`${key}`);
                                    });
                                    return {
                                        words,
                                        fontNames,
                                        extracted: layout.text(),
                                        hasFirstGlyph: layout.text().includes(bmpGlyphs[0] ?? ''),
                                        hasOverflowGlyph: layout.text().includes(bmpGlyphs[260] ?? ''),
                                        hasAstralGlyph: layout.text().includes(astralGlyph),
                                    };
                                }),
                            ),
                        ),
                    ),
                ),
                Effect.scoped,
            );

            assert.strictEqual(outcome.words, chunks.length);
            assert.isAtLeast(outcome.fontNames.length, 2);
            assert.isTrue(outcome.hasFirstGlyph);
            assert.isTrue(outcome.hasOverflowGlyph);
            assert.isTrue(outcome.hasAstralGlyph);
        }),
    );

    it.effect(
        'guards ppu-paddle-ocr patch: fillCells and moveBlock preserve TableCell.lines in source coordinates and readWithScripts merges Arabic with default digits',
        Effect.fnUntraced(function* () {
            const { fillCells, moveBlock, readWithScripts } = yield* loadPaddlePatchModules;

            const cellSlot = { row: 0, column: 0, rowSpan: 1, columnSpan: 1, header: true, box: { x: 10, y: 20, width: 100, height: 40 } };
            const item: DocumentItem = { kind: 'text', text: 'Amount', box: { x: 15, y: 25, width: 60, height: 18 }, confidence: 0.96 };
            const filled = fillCells([cellSlot], [item]);
            assert.strictEqual(filled.length, 1);
            assert.strictEqual(filled[0]?.lines.length, 1);
            assert.strictEqual(filled[0]?.lines[0]?.[0]?.text, 'Amount');

            const moved = moveBlock(
                { type: 'table', label: 'table', box: { x: 10, y: 20, width: 100, height: 40 }, text: 'Amount', cells: [...filled], html: '<table></table>', confidence: 0.95 },
                ({ x, y, width, height }) => ({ x: x + 100, y: y + 200, width, height }),
            );
            assert.strictEqual(moved.type, 'table');
            if (moved.type === 'table') {
                assert.deepStrictEqual(moved.cells[0]?.box, { x: 110, y: 220, width: 100, height: 40 });
                assert.deepStrictEqual(moved.cells[0]?.lines[0]?.[0]?.box, { x: 115, y: 225, width: 60, height: 18 });
            }

            const box = { x: 0, y: 0, width: 200, height: 24 };
            const defaultReading: RecognitionResult = {
                text: 'aaaa 123 bbbb',
                box,
                confidence: 0.85,
                positions: [0.05, 0.1, 0.15, 0.2, 0.3, 0.42, 0.5, 0.58, 0.68, 0.78, 0.84, 0.9, 0.95],
            };
            const arabicReader = {
                characters: ['ا', 'ل', 'ع', 'د', 'ك', 'ب', 'ي', 'ر', '1', '2', '3', 'a', 'b'],
                read: async (): Promise<RecognitionResult[]> => [
                    {
                        text: 'العدد 1 كبير',
                        box,
                        confidence: 0.94,
                        positions: [0.04, 0.08, 0.12, 0.16, 0.2, 0.3, 0.5, 0.68, 0.78, 0.84, 0.9, 0.95],
                    },
                ],
            };
            const merged = yield* Effect.promise(() =>
                readWithScripts(
                    {},
                    [defaultReading],
                    [arabicReader],
                    ['a', 'b', '1', '2', '3', ' '],
                    {},
                ),
            );
            assert.strictEqual(merged.length, 1);
            assert.include(merged[0]?.text ?? '', '123');
            assert.include(merged[0]?.text ?? '', 'العدد');
            assert.include(merged[0]?.text ?? '', 'كبير');

            const pureLatinBox = { x: 0, y: 40, width: 120, height: 24 };
            const pureLatinDefault: RecognitionResult = { text: 'Hello 42', box: pureLatinBox, confidence: 0.98 };
            const noisyScriptReader = {
                characters: ['ا', 'x', 'y', 'z'],
                read: async (): Promise<RecognitionResult[]> => [{ text: 'xyz', box: pureLatinBox, confidence: 0.99 }],
            };
            const preservedLatin = yield* Effect.promise(() =>
                readWithScripts({}, [pureLatinDefault], [noisyScriptReader], ['H', 'e', 'l', 'o', '4', '2', ' '], {}),
            );
            assert.strictEqual(preservedLatin[0]?.text, 'Hello 42');
        }),
    );

    it.effect(
        'falls back cleanly at the 45-degree skew singularity in PaddleEngine and maps furniture, tables, and script presets',
        Effect.fnUntraced(function* () {
            const createdScripts: (readonly string[])[] = [];
            class FakePaddleService {
                readonly #scripts: readonly string[];
                constructor(options: PaddleOptions & { readonly document?: DocumentOptions }) {
                    this.#scripts = options.document?.scripts ?? [];
                    createdScripts.push(this.#scripts);
                }
                initialize = () => Promise.resolve();
                destroy = () => Promise.resolve();
                recognizeDocumentPage = () =>
                    Promise.resolve({
                        rotation: 0 as QuarterTurn,
                        skew: 45,
                        blocks: [
                            { type: 'text' as const, label: 'header' as const, box: { x: 0, y: 0, width: 100, height: 20 }, text: 'Header', lines: [[{ kind: 'text' as const, text: 'Header', box: { x: 0, y: 0, width: 100, height: 20 }, confidence: 0.9 }]] },
                            {
                                type: 'table' as const,
                                label: 'table' as const,
                                box: { x: 10, y: 40, width: 120, height: 60 },
                                text: 'Cell',
                                html: '<table></table>',
                                confidence: 0.92,
                                cells: [
                                    {
                                        row: 0,
                                        column: 0,
                                        rowSpan: 1,
                                        columnSpan: 1,
                                        header: true,
                                        box: { x: 10, y: 40, width: 120, height: 60 },
                                        text: 'Total 99',
                                        lines: [[{ kind: 'text' as const, text: 'Total 99', box: { x: 12, y: 45, width: 80, height: 18 }, confidence: 0.95 }]],
                                    },
                                ],
                            },
                        ],
                        markdown: '',
                        width: 200,
                        height: 200,
                        textSource: 'ocr' as const,
                    });
            }

            const paddleLayer = PaddleEngine.layer(() =>
                Promise.resolve({
                    PaddleOcrService: FakePaddleService,
                    MODEL_PRESETS: { 'v3-arabic-mobile': {}, 'v5-arabic-mobile': {} } as Readonly<Record<never, unknown>>,
                }),
            )({
                model: { detection: '', recognition: '', charactersDictionary: '', layout: '' },
            });

            const bitmap = Raster.Bitmap.make({ data: new Uint8ClampedArray(200 * 200 * 4), width: 200, height: 200, resolution: { x: 72, y: 72 } });
            const recognition = yield* Recognizer.use((rec) => rec.recognize(bitmap, { languages: [new Intl.Locale('ar')] })).pipe(Effect.provide(paddleLayer));

            assert.strictEqual(recognition.blocks.length, 2);
            assert.strictEqual(recognition.blocks[0]?._tag, 'Artifact');
            assert.strictEqual(recognition.blocks[1]?._tag, 'Table');

            const words = recognition.words();
            assert.isAbove(words.length, 0);
            words.forEach(({ quad }) => {
                assert.isTrue(Number.Number.isFinite(quad.upperLeft.x));
                assert.isTrue(Number.Number.isFinite(quad.lowerRight.y));
                assert.isFalse(quad.bounds.isEmpty);
            });
            assert.isTrue(createdScripts.some((scripts) => scripts.includes('v5-arabic-mobile')));
        }),
    );
});

describe('Typesetting.pdf Typst compilation to PDF/A-2b and PDF/UA-1', () => {
    it.effect(
        'compiles Typst markup to PDF/A-2b and tagged PDF/UA-1 and rejects malformed markup or unsupported standards',
        Effect.fnUntraced(function* () {
            const source = { main: '#set document(title: "Spec")\n= Heading One\nHello Typst world.' };

            const pdfA2b = yield* Typesetting.pdf(source, { standard: '2b' });
            const a2bInfo = yield* Document.open(pdfA2b).pipe(
                Effect.flatMap((doc) => Effect.all({ meta: Metadata.read(doc), text: Text.extract({ document: doc, index: 0 }).pipe(Effect.map((l) => l.text())) })),
                Effect.scoped,
            );
            assert.include(a2bInfo.meta.claims, '2b');
            assert.include(a2bInfo.text, 'Hello Typst world.');

            const pdfUa1 = yield* Typesetting.pdf(source, { standard: 'ua1', tagged: true });
            const ua1Info = yield* Document.open(pdfUa1).pipe(
                Effect.flatMap((doc) => Effect.all({ meta: Metadata.read(doc), structure: Structure.read(doc) })),
                Effect.scoped,
            );
            assert.include(ua1Info.meta.claims, 'ua1');
            assert.isTrue(Option.isSome(ua1Info.structure));

            const malformed = yield* Typesetting.pdf({ main: '#let broken = (' }).pipe(Effect.flip);
            assert.strictEqual(malformed.reason._tag, 'Malformed');

            const unsupported = yield* Typesetting.pdf(source, { standard: 'x1a' }).pipe(Effect.flip);
            assert.strictEqual(unsupported.reason._tag, 'Unsupported');
            assert.strictEqual(unsupported.reason.engine, 'typst');
        }),
    );
});
