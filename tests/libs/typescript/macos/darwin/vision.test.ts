import { Buffer } from 'node:buffer';
import { closeSync } from 'node:fs';
import { constants } from 'node:os';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { Vision } from '@rasm/darwin/vision';
import { VisionRecognizer } from '@rasm/darwin/vision-recognizer';
import { Raster } from '@rasm/pdf/content/raster';
import { PdfError } from '@rasm/pdf/errors';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Effect, Fiber, Layer, Schema, Struct } from 'effect';
import { Assert, TestClock } from 'effect/testing';

// --- [VALUES] --------------------------------------------------------------------------

const { darwin_vision_status_pending, darwin_vision_status_ready, darwin_vision_status_failed } = sdk.enumerations.darwin_vision_status;

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRequest = Schema.decodeSync(Json);
const encodeReply = Schema.encodeEffect(Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const BOUNDS = [
    [2, 3],
    [13, 4],
];

const ENGLISH = new Intl.Locale('en-US');
const FAILED = { _tag: 'DarwinExportsError', reason: 'vision', values: [], message: 'vision failed', recoverySuggestion: 'try a smaller image', cause: { name: 'VNErrorDomain', message: 'internal error', cause: { code: 20, details: ['pixel format'] } } };
const IMAGE = Raster.make({ data: new Uint8ClampedArray(20 * 10 * 4).fill(255), width: 20, height: 10, x: 0, y: 0, resolution: { x: 72, y: 72 } });
const QUAD = { upperLeft: [2, 3], upperRight: [15, 3], lowerLeft: [2, 7], lowerRight: [15, 7] };
const LINE = { text: 'Cell', quad: QUAD, words: [{ text: 'Cell', quad: QUAD }], confidence: 0.72, languages: ['en'] };
const TEXT = { transcript: 'Cell', bounds: BOUNDS, lines: [LINE] };
const CONTAINER = { text: TEXT, bounds: BOUNDS, paragraphs: [], tables: [], lists: [], barcodes: [] };

const textRequest = { languages: [ENGLISH], words: [], level: 'Fast' } as const;

const mockVision = Effect.fnUntraced(function* (reply: unknown, status: number = darwin_vision_status_ready, complete: (writer: number) => void = closeSync, output: 'null' | 'json' | 'malformed' = 'json') {
    const [{ ffi, functions, createValue }, stack] = yield* Effect.all([Ffi, Ffi.scopedStack]);
    const { functions: libc } = yield* Effect.acquireDisposable(Effect.sync(() => ffi.dlopen(null, { pipe: { arguments: ['pointer'], return: 'i32' } })));
    const job = yield* Effect.fromResult(createValue(output === 'malformed' ? '{"lines":' : yield* encodeReply(reply), stack));
    const start: (...args: Parameters<typeof functions.darwin_vision_text_start>) => bigint = (_image, _input, _length, completion) => {
        assertInstanceOf(completion, Int32Array);
        const descriptors = Int32Array.of(-1, -1);
        assert.strictEqual(libc.pipe(descriptors), 0);
        const [reader = -1, writer = -1] = descriptors;
        completion.set([reader]);
        complete(writer);
        return job;
    };
    const text = vi.spyOn(functions, 'darwin_vision_text_start').mockImplementation(start);
    const document = vi.spyOn(functions, 'darwin_vision_document_start').mockImplementation(start);
    const closed = vi.spyOn(functions, 'darwin_vision_request_close').mockReturnValue(undefined);
    const copied = vi.spyOn(functions, 'darwin_vision_request_copy_result').mockImplementation((request, result) => {
        assert.strictEqual(request, job);
        assertInstanceOf(result, BigUint64Array);
        result.set([output === 'null' ? 0n : functions.CFRetain(job)]);
        return status;
    });
    return { vision: yield* Vision.make, text, document, copied, closed, job };
});

const recognizeImage = (options: typeof VisionRecognizer.Options.Type, reply: unknown) =>
    Effect.flatMap(mockVision(reply), ({ vision }) => Recognizer.use((recognizer) => recognizer.recognize(IMAGE, { languages: [ENGLISH] })).pipe(Effect.provide(VisionRecognizer.layerNoDeps(options).pipe(Layer.provide(Layer.succeed(Vision, vision))))));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Vision.layer, { excludeTestServices: true })('Vision of the native library', (suite) => {
    suite.effect(
        'reports the setting the library refuses, before it recognizes anything',
        Effect.fnUntraced(function* () {
            const { recognizeDocument, recognizeText } = yield* Vision;
            const count = yield* Effect.flip(recognizeDocument(IMAGE, { maximumCandidateCount: 0 }));
            assert.include(count.reason, { _tag: 'BadArgument', method: 'recognizeDocument' });
            assert.include(count.message, '0 lies outside 1...10');
            assert.include((yield* Effect.flip(recognizeText(IMAGE, { regionOfInterest: { x: 0.5, y: 0, width: 0.6, height: 1 } }))).message, 'Region lies outside the unit square');
        }),
    );
});

layer(Ffi.layer)('Vision of a scripted library', (suite) => {
    suite.effect.each([
        { width: 0, height: 8, data: new Uint8ClampedArray(0) },
        { width: 8, height: 0, data: new Uint8ClampedArray(0) },
        { width: 1.5, height: 4, data: new Uint8ClampedArray(24) },
        { width: 5, height: 4, data: new Uint8ClampedArray(60) },
    ])(
        'refuses $data.length samples as a $width by $height image before starting a request',
        Effect.fnUntraced(function* (image) {
            const { vision, text } = yield* mockVision([]);
            const failed = yield* Effect.flip(vision.recognizeText(image, textRequest));
            assert.strictEqual(failed.reason._tag, 'BadArgument');
            assert.strictEqual(text.mock.calls.length, 0);
        }),
    );

    suite.effect(
        'describes the image to Core Graphics as rows of 8-bit RGBA pixels',
        Effect.fnUntraced(function* () {
            const { functions } = yield* Ffi;
            const imaged = vi.spyOn(functions, 'CGImageCreate');
            const { vision } = yield* mockVision([]);
            yield* vision.recognizeText(IMAGE, textRequest);
            assert.deepStrictEqual(
                imaged.mock.calls.map((described) => described.slice(0, 5)),
                [[20, 10, 8, 32, 80]],
            );
        }),
    );

    suite.effect(
        'sends the request as UTF-8 JSON naming each language without its extensions, accurate in any language where none is stated',
        Effect.fnUntraced(function* () {
            const { vision, text } = yield* mockVision([]);
            yield* vision.recognizeText(IMAGE, { languages: [new Intl.Locale('en-US-u-nu-latn')], words: ['Größe'], level: 'Fast' });
            yield* vision.recognizeText(IMAGE);
            assert.deepStrictEqual(
                text.mock.calls.map(([, request, length]) => {
                    assertInstanceOf(request, Buffer);
                    return decodeRequest(request.toString('utf-8', 0, Number(length)));
                }),
                [
                    { languages: ['en-US'], words: ['Größe'], level: 'Fast' },
                    { languages: [], words: [], level: 'Accurate' },
                ],
            );
        }),
    );

    suite.effect(
        'copies the reply once after the completion pipe closes',
        Effect.fnUntraced(function* () {
            const writers = yield* Ffi.scopedStack;
            const { vision, copied, closed, job } = yield* mockVision([LINE], darwin_vision_status_ready, (writer) => {
                writers.adopt(writer, closeSync);
            });
            const pending = yield* vision.recognizeText(IMAGE, textRequest).pipe(Effect.forkChild({ startImmediately: true }));
            assertUndefined(pending.pollUnsafe());
            assert.strictEqual(copied.mock.calls.length, 0);
            writers.dispose();
            const lines = yield* Fiber.join(pending);
            assert.deepStrictEqual(
                lines.map(({ text, confidence }) => ({ text, confidence })),
                [{ text: 'Cell', confidence: 0.72 }],
            );
            assert.strictEqual(copied.mock.calls.length, 1);
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
        }),
    );

    suite.effect(
        'returns the errno saved on failed start without taking a descriptor or closing a request',
        Effect.fnUntraced(function* () {
            const { ffi, functions } = yield* Ffi;
            const { vision, text, copied, closed } = yield* mockVision([]);
            const slot = functions.__error();
            text.mockImplementation((_image, _input, _length, completion) => {
                assertInstanceOf(completion, Int32Array);
                completion.set([-1]);
                ffi.setInt32(slot, 0, constants.errno.EACCES);
                return 0n;
            });
            const failure = yield* Effect.flip(vision.recognizeText(IMAGE, textRequest));
            assert.include(failure.reason, { _tag: 'PermissionDenied', method: 'recognizeText' });
            assert.deepStrictEqual([text.mock.calls.length, copied.mock.calls, closed.mock.calls], [1, [], []]);
        }),
    );

    suite.effect.each([
        { name: 'an unsupported request', reply: { $error: { _tag: 'DarwinExportsError', reason: 'unsupported', values: ['tlh'], message: 'unsupported language' } }, status: darwin_vision_status_ready, tag: 'BadArgument' },
        { name: 'a setting Vision holds outside its limits', reply: { $error: { _tag: 'DarwinExportsError', reason: 'malformed', values: [], message: '0 lies outside 1...10' } }, status: darwin_vision_status_ready, tag: 'BadArgument' },
        { name: 'a Vision failure', reply: { $error: { _tag: 'DarwinExportsError', reason: 'vision', values: [], message: 'vision failed' } }, status: darwin_vision_status_ready, tag: 'Unknown' },
        { name: 'a reply of another shape', reply: [{ text: 'Cell' }], status: darwin_vision_status_ready, tag: 'InvalidData' },
    ])(
        'reports $name as $tag and closes the request',
        Effect.fnUntraced(function* ({ reply, status, tag }) {
            const { vision, closed, job } = yield* mockVision(reply, status);
            const failed = yield* Effect.flip(vision.recognizeText(IMAGE, { languages: [ENGLISH], words: [], level: 'Accurate' }));
            assert.strictEqual(failed.reason._tag, tag);
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
        }),
    );

    suite.effect.each([
        { status: darwin_vision_status_ready, output: 'null' },
        { status: darwin_vision_status_pending, output: 'null' },
        { status: darwin_vision_status_failed, output: 'null' },
        { status: darwin_vision_status_pending, output: 'json' },
        { status: darwin_vision_status_failed, output: 'json' },
        { status: darwin_vision_status_ready, output: 'malformed' },
        { status: darwin_vision_status_ready, output: 'unreadable' },
    ] as const)(
        'rejects $output for status $status after EOF and balances the transferred retain',
        Effect.fnUntraced(function* ({ status, output }) {
            const { functions } = yield* Ffi;
            const { vision, job, copied, closed } = yield* mockVision([], status, closeSync, output === 'unreadable' ? 'json' : output);
            const retained = vi.spyOn(functions, 'CFRetain');
            const released = vi.spyOn(functions, 'CFRelease');
            const convert = functions.CFStringCreateExternalRepresentation;
            vi.spyOn(functions, 'CFStringCreateExternalRepresentation').mockImplementation(output === 'unreadable' ? () => 0n : convert);
            const failed = yield* Effect.flip(vision.recognizeText(IMAGE, textRequest));
            assert.strictEqual(failed.reason._tag, 'InvalidData');
            assert.strictEqual(copied.mock.calls.length, 1);
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
            const transfers = output === 'null' ? [] : [[job]];
            assert.deepStrictEqual(
                retained.mock.calls.filter(([ref]) => ref === job),
                transfers,
            );
            assert.deepStrictEqual(
                released.mock.calls.filter(([ref]) => ref === job),
                transfers,
            );
        }),
    );

    suite.effect.each([
        { fault: 'vision', tag: 'Unknown' },
        { fault: 'encoding', tag: 'InvalidData' },
    ])(
        'keeps the recovery suggestion and nested cause of a $fault refusal',
        Effect.fnUntraced(function* ({ fault, tag }) {
            const failure = { ...FAILED, reason: fault };
            const { vision } = yield* mockVision({ $error: failure });
            const { reason } = yield* Effect.flip(vision.recognizeText(IMAGE, textRequest));
            assert.deepStrictEqual<unknown>([reason._tag, reason.cause, reason.description], [tag, failure, 'vision failed']);
        }),
    );

    suite.effect(
        'gives up a request still waiting for an earlier one at its own deadline, before it takes an image',
        Effect.fnUntraced(function* () {
            const writers = yield* Ffi.scopedStack;
            const { functions } = yield* Ffi;
            const imaged = vi.spyOn(functions, 'CGImageCreate');
            const { vision, text, document, copied, closed, job } = yield* mockVision([LINE], darwin_vision_status_ready, (writer) => {
                writers.adopt(writer, closeSync);
            });
            const earlier = yield* vision.recognizeText(IMAGE, textRequest).pipe(Effect.forkChild({ startImmediately: true }));
            const waiting = yield* vision.recognizeDocument(IMAGE, { timeout: '1 second' }).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* TestClock.adjust('1 second');
            assert.strictEqual((yield* Fiber.join(waiting)).reason._tag, 'TimedOut');
            assert.deepStrictEqual<unknown>([imaged.mock.calls.length, text.mock.calls.length, document.mock.calls, copied.mock.calls, closed.mock.calls], [1, 1, [], [], []]);
            writers.dispose();
            assert.strictEqual((yield* Fiber.join(earlier)).length, 1);
            assert.deepStrictEqual<unknown>([document.mock.calls, copied.mock.calls.length], [[], 1]);
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
        }),
    );

    suite.effect(
        'interrupts its caller when Vision cancels the request',
        Effect.fnUntraced(function* () {
            const { vision } = yield* mockVision({ $error: { _tag: 'DarwinExportsError', reason: 'cancelled', values: [], message: 'cancelled' } });
            const exit = yield* Effect.exit(vision.recognizeText(IMAGE, { languages: [ENGLISH], words: [], level: 'Accurate' }));
            Assert.hasInterruptsOnly(exit);
        }),
    );

    suite.effect(
        'closes a request still pending at its deadline',
        Effect.fnUntraced(function* () {
            const writers = yield* Ffi.scopedStack;
            const { vision, closed, job, copied } = yield* mockVision([], darwin_vision_status_pending, (writer) => {
                writers.adopt(writer, closeSync);
            });
            const pending = yield* vision.recognizeText(IMAGE, { ...textRequest, timeout: '1 second' }).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* TestClock.adjust('999 millis');
            assertUndefined(pending.pollUnsafe());
            assert.deepStrictEqual([copied.mock.calls, closed.mock.calls], [[], []]);
            yield* TestClock.adjust('1 millis');
            assert.strictEqual((yield* Fiber.join(pending)).reason._tag, 'TimedOut');
            assert.deepStrictEqual(copied.mock.calls, []);
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
        }),
    );

    suite.effect(
        'gives the payload of a barcode as its bytes, a confidence of zero, and the lists left closed in each document alone',
        Effect.fnUntraced(function* () {
            const code = { symbology: 'qr', confidence: 0, supplementalCompositeType: 'gs1TypeA' };
            const nested = (text: typeof TEXT) => [{ cells: [{ rows: [0, 0], columns: [0, 0], content: { ...CONTAINER, text } }] }];
            const contents = { ...TEXT, detectedData: [] };
            const { vision } = yield* mockVision({
                documents: [
                    { ...CONTAINER, barcodes: [{ ...code, payloadData: 'AID/' }], unexpandedListIndices: [1], tables: nested(contents) },
                    { ...CONTAINER, barcodes: [{ symbology: 'qr' }], tables: nested(TEXT) },
                ],
            });
            const { documents } = yield* vision.recognizeDocument(IMAGE);
            assert.deepStrictEqual<unknown>(
                documents.map(({ barcodes, unexpandedListIndices, tables }) => [barcodes, unexpandedListIndices, tables[0]?.cells[0]?.content.text.detectedData]),
                [
                    [[{ ...code, payloadData: Uint8Array.of(0, 128, 255) }], [1], []],
                    [[{ symbology: 'qr' }], undefined, undefined],
                ],
            );
        }),
    );

    suite.effect.each([
        { range: [4, 2], fault: 'end before they start' },
        { range: [0, Number.MAX_SAFE_INTEGER], fault: 'are more than a number counts' },
    ])(
        'refuses a table cell whose rows $range $fault',
        Effect.fnUntraced(function* ({ range }) {
            const { vision } = yield* mockVision({ documents: [{ ...CONTAINER, tables: [{ cells: [{ rows: range, columns: [0, 0], content: CONTAINER }] }] }] });
            assert.strictEqual((yield* Effect.flip(vision.recognizeDocument(IMAGE))).reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'projects a document into headings, lists, tables, and the paragraphs none of them hold',
        Effect.fnUntraced(function* () {
            const mixed = { transcript: 'Cell Tail', lines: [{ ...LINE, text: 'Cell Tail', words: [...LINE.words, { text: 'Tail', quad: { upperLeft: [16, 3], upperRight: [19, 3], lowerLeft: [16, 7], lowerRight: [19, 7] } }] }] };
            const loose = { upperLeft: [0, 8], upperRight: [10, 8], lowerLeft: [0, 10], lowerRight: [10, 10] };
            const recognized = yield* recognizeImage(
                { request: 'Documents', words: ['Cell'] },
                {
                    documents: [
                        {
                            ...CONTAINER,
                            text: mixed,
                            paragraphs: [mixed],
                            title: TEXT,
                            lists: [
                                {
                                    bounds: BOUNDS,
                                    items: [
                                        { marker: '1.', transcript: 'Cell', content: CONTAINER },
                                        { marker: '2.', transcript: 'Cell Cell', content: { ...CONTAINER, text: { ...TEXT, lines: [LINE, LINE] } } },
                                    ],
                                },
                            ],
                            tables: [
                                {
                                    bounds: BOUNDS,
                                    cells: [
                                        { rows: [2, 4], columns: [7, 8], content: CONTAINER },
                                        { rows: [5, 5], columns: [0, 0], content: { text: { transcript: 'Loose', lines: [{ text: 'Loose', quad: loose, words: [{ text: 'Loose', quad: loose }], confidence: 0.9, languages: ['en'] }] }, paragraphs: [], tables: [], lists: [], barcodes: [] } },
                                    ],
                                },
                            ],
                        },
                    ],
                },
            );
            const cell = { confidence: 0.72, words: [{ text: 'Cell', confidence: 0.72, quad: { upperLeft: { x: 2, y: 3 }, upperRight: { x: 15, y: 3 }, lowerLeft: { x: 2, y: 7 }, lowerRight: { x: 15, y: 7 } } }] } as const;
            assert.deepStrictEqual(yield* Schema.encodeEffect(Recognition)(recognized), {
                width: 20,
                height: 10,
                x: 0,
                y: 0,
                resolution: { x: 72, y: 72 },
                rotation: 0,
                blocks: [
                    { _tag: 'Heading', level: 1, lines: [cell] },
                    { _tag: 'List', items: [[cell], [cell, cell]] },
                    { _tag: 'Table', cells: [{ row: 2, column: 7, rowSpan: 3, columnSpan: 2, header: false, bounds: { x: 2, y: 3, width: 13, height: 4 }, lines: [cell] }] },
                    { _tag: 'Paragraph', lines: [{ confidence: 0.72, words: [{ text: 'Tail', confidence: 0.72, quad: { upperLeft: { x: 16, y: 3 }, upperRight: { x: 19, y: 3 }, lowerLeft: { x: 16, y: 7 }, lowerRight: { x: 19, y: 7 } } }] }] },
                    { _tag: 'Paragraph', lines: [{ confidence: 0.9, words: [{ text: 'Loose', confidence: 0.9, quad: { upperLeft: { x: 0, y: 8 }, upperRight: { x: 10, y: 8 }, lowerLeft: { x: 0, y: 10 }, lowerRight: { x: 10, y: 10 } } }] }] },
                ],
            });
        }),
    );

    suite.effect(
        'reads the words of a cell without bounds once, beside its table, so they decide no direction of the table',
        Effect.fnUntraced(function* () {
            const content = (text: string, from: number, to: number) => {
                const quad = { upperLeft: [from, 2], upperRight: [to, 2], lowerLeft: [from, 6], lowerRight: [to, 6] };
                const line = { text, quad, words: [{ text, quad }], confidence: 0.9, languages: [] };
                return { ...Struct.omit(CONTAINER, ['bounds']), text: { transcript: text, lines: [line] } };
            };
            const cells = [
                { rows: [0, 0], columns: [0, 0], content: content('א', 0, 3) },
                {
                    rows: [0, 0],
                    columns: [1, 1],
                    content: {
                        ...content('A', 4, 8),
                        bounds: [
                            [4, 2],
                            [4, 4],
                        ],
                    },
                },
            ];
            const tables = [
                {
                    bounds: [
                        [0, 2],
                        [8, 4],
                    ],
                    cells,
                },
            ];
            const recognized = yield* recognizeImage({ request: 'Documents' }, { documents: [{ ...CONTAINER, text: { transcript: '', lines: [] }, paragraphs: [content('Z', 12, 16).text], tables }] });
            assert.deepStrictEqual<readonly string[]>(
                recognized.words.map(({ text }) => text),
                ['A', 'א', 'Z'],
            );
        }),
    );

    suite.effect.each([
        {
            page: 'blocks side by side on a page that leans',
            blocks: [
                ['right', 11, 2, 4],
                ['left', 0, 3, 4],
            ],
            read: ['left', 'right'],
        },
        {
            page: 'a tall block beside two short ones',
            blocks: [
                ['second', 10, 5, 4],
                ['first', 12, 0, 4],
                ['tall', 0, 0, 9],
            ],
            read: ['tall', 'first', 'second'],
        },
    ] as const)(
        'reads $page in the order $read',
        Effect.fnUntraced(function* ({ blocks, read }) {
            const paragraphs = blocks.map(([text, x, y, height]) => ({ transcript: text, lines: [{ text, confidence: 0.9, quad: { upperLeft: [x, y], upperRight: [x + 8, y], lowerLeft: [x, y + height], lowerRight: [x + 8, y + height] }, words: [], languages: [] }] }));
            const recognized = yield* recognizeImage({ request: 'Documents' }, { documents: [{ ...CONTAINER, text: { transcript: '', lines: [] }, paragraphs }] });
            assert.deepStrictEqual<readonly string[]>(
                recognized.words.map(({ text }) => text),
                read,
            );
        }),
    );

    suite.effect(
        'reads the paragraphs of two columns under a title one column after the other',
        Effect.fnUntraced(function* () {
            const line = (text: string, x: number, y: number) => {
                const quad = { upperLeft: [x, y], upperRight: [x + 8, y], lowerLeft: [x, y + 1], lowerRight: [x + 8, y + 1] };
                return { text, quad, words: [{ text, quad }], confidence: 0.9, languages: ['en'] };
            };
            const toParagraph = (...lines: readonly ReturnType<typeof line>[]) => ({ transcript: lines.map(({ text }) => text).join('\n'), lines });
            const title = toParagraph(line('Title', 0, 0));
            const paragraphs = [toParagraph(line('left', 0, 2), line('one', 0, 4)), toParagraph(line('right', 10, 2), line('two', 10, 4), line('three', 10, 6))];
            const { text } = yield* recognizeImage({ request: 'Documents' }, { documents: [{ ...CONTAINER, title, paragraphs, text: toParagraph(...[title, ...paragraphs].flatMap(({ lines }) => lines)) }] });
            assert.deepStrictEqual(text.split(/\s+/v).filter(Boolean), ['Title', 'left', 'one', 'right', 'two', 'three']);
        }),
    );

    suite.effect(
        'writes a space between two words only where their line holds one',
        Effect.fnUntraced(function* () {
            const words = ['Tokyo', ',', '東京', 'タワー', '入口'].map((text, index) => ({ text, quad: { upperLeft: [index * 5, 0], upperRight: [index * 5 + 4, 0], lowerLeft: [index * 5, 4], lowerRight: [index * 5 + 4, 4] } }));
            const { text } = yield* recognizeImage({ request: 'Text', level: 'Accurate' }, [{ text: 'Tokyo, 東京タワー 入口', quad: QUAD, words, confidence: 0.9, languages: ['ja'] }]);
            assert.strictEqual(text.trim(), 'Tokyo, 東京タワー 入口');
        }),
    );

    suite.effect(
        'keeps a text line by its words, or by its transcript where a word covers no area, and drops one blank, without a confidence or without an area',
        Effect.fnUntraced(function* () {
            const flat = { ...QUAD, lowerLeft: [2, 7], lowerRight: [2, 7] };
            const turned = { upperLeft: QUAD.lowerLeft, upperRight: QUAD.lowerRight, lowerLeft: QUAD.upperLeft, lowerRight: QUAD.upperRight };
            const line = { confidence: 0.2, quad: QUAD, words: [], languages: [] };
            const recognized = yield* recognizeImage({ request: 'Text', level: 'Fast', words: ['Cell'] }, [
                LINE,
                { ...line, text: 'noise' },
                {
                    ...line,
                    text: 'two words',
                    words: [
                        { text: 'two', quad: QUAD },
                        { text: 'words', quad: flat },
                    ],
                },
                { ...line, text: 'turned', quad: turned },
                { ...line, text: '   ' },
                { ...line, text: 'flat', quad: flat },
                { ...Struct.omit(line, ['confidence']), text: 'unscored' },
            ]);
            assert.deepStrictEqual(
                recognized.blocks.map(({ _tag }) => _tag),
                ['Paragraph', 'Paragraph', 'Paragraph', 'Paragraph'],
            );
            assert.deepStrictEqual(
                recognized.words.map(({ text, confidence }) => ({ text, confidence })),
                [
                    { text: 'Cell', confidence: 0.72 },
                    { text: 'noise', confidence: 0.2 },
                    { text: 'two words', confidence: 0.2 },
                    { text: 'turned', confidence: 0.2 },
                ],
            );
        }),
    );

    suite.effect.each([
        { reason: 'unsupported', expected: 'Unsupported' },
        { reason: 'vision', expected: 'Failed' },
    ])(
        'reports a Vision $reason failure to PDF recognition as $expected',
        Effect.fnUntraced(function* ({ reason, expected }) {
            const denied = yield* Effect.flip(recognizeImage({ request: 'Text' }, { $error: { _tag: 'DarwinExportsError', reason, values: [], message: 'refused' } }));
            assertInstanceOf(denied, PdfError);
            assert.deepStrictEqual<unknown>(denied.reason, { _tag: expected, engine: 'vision' });
        }),
    );
});
