import { Buffer } from 'node:buffer';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Vision } from '@rasm/darwin/frameworks/vision';
import { VisionRecognizer } from '@rasm/darwin/frameworks/vision-recognizer';
import { Notifications } from '@rasm/darwin/notifications';
import { sdk } from '@rasm/darwin/sdk';
import { Raster } from '@rasm/pdf/content/raster';
import { PdfError } from '@rasm/pdf/errors';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Cause, Effect, Exit, Fiber, Layer, Schema, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { TestClock } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeReply = Schema.encodeEffect(Json);
const decodeRequest = Schema.decodeSync(Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const { darwin_vision_status_pending, darwin_vision_status_ready, darwin_vision_status_failed } = sdk.enumerations.darwin_vision_status;
const ENGLISH = new Intl.Locale('en-US');
const IMAGE = Raster.make({ data: new Uint8ClampedArray(20 * 10 * 4).fill(255), width: 20, height: 10, x: 0, y: 0, resolution: { x: 72, y: 72 } });
const QUAD = { upperLeft: [2, 3], upperRight: [15, 3], lowerLeft: [2, 7], lowerRight: [15, 7] };
const BOUNDS = [
    [2, 3],
    [13, 4],
];
const LINE = { text: 'Cell', quad: QUAD, words: [{ text: 'Cell', quad: QUAD }], confidence: 0.72, languages: ['en'] };
const TEXT = { transcript: 'Cell', bounds: BOUNDS, lines: [LINE] };
const CONTAINER = { text: TEXT, bounds: BOUNDS, paragraphs: [], tables: [], lists: [], barcodes: [] };

const textRequest = { languages: [ENGLISH], words: [], level: 'Fast' } as const;

const answering = Effect.fnUntraced(function* (reply: unknown, statuses: readonly number[] = [darwin_vision_status_ready], posts: Stream.Stream<string> = Stream.fromIterable(statuses.map(String))) {
    const [{ functions }, cf, stack] = yield* Effect.all([Ffi, CoreFoundation, Ffi.scopedStack]);
    const job = yield* Effect.fromResult(cf.createValue(yield* encodeReply(reply), stack));
    const text = vi.spyOn(functions, 'darwin_vision_text_start').mockReturnValue(job);
    vi.spyOn(functions, 'darwin_vision_document_start').mockReturnValue(job);
    const closed = vi.spyOn(functions, 'darwin_vision_request_close').mockReturnValue(undefined);
    const pending = statuses.values();
    const copied = vi.spyOn(functions, 'darwin_vision_request_copy_result').mockImplementation((request, result) => {
        assert.strictEqual(request, job);
        assertInstanceOf(result, BigUint64Array);
        const status = pending.next().value ?? darwin_vision_status_pending;
        result.set([status === darwin_vision_status_ready ? functions.CFRetain(job) : 0n]);
        return status;
    });
    const vision = yield* Vision.make.pipe(Effect.provide(Layer.mock(Notifications, { watch: () => Effect.succeed(posts) })));
    return { vision, text, copied, closed, job };
});

const recognizing = (options: typeof Recognizer.VisionOptions.Type, reply: unknown) =>
    Effect.flatMap(answering(reply), ({ vision }) => Recognizer.use((recognizer) => recognizer.recognize(IMAGE, { languages: [ENGLISH] })).pipe(Effect.provide(VisionRecognizer(options).pipe(Layer.provide(Layer.succeed(Vision, vision))))));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.mergeAll(CoreFoundation.layer, Ffi.layer, SecureRandom.layerWebCrypto))('Vision', (suite) => {
    suite.effect.each([
        { width: 0, height: 8, data: new Uint8ClampedArray(0) },
        { width: 8, height: 0, data: new Uint8ClampedArray(0) },
        { width: 1.5, height: 4, data: new Uint8ClampedArray(24) },
        { width: 5, height: 4, data: new Uint8ClampedArray(60) },
    ])(
        'refuses $data.length samples as a $width by $height image before starting a request',
        Effect.fnUntraced(function* (image) {
            const { vision, text } = yield* answering([]);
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
            const { vision } = yield* answering([]);
            yield* vision.recognizeText(IMAGE, textRequest);
            assert.deepStrictEqual(
                imaged.mock.calls.map((described) => described.slice(0, 5)),
                [[20, 10, 8, 32, 80]],
            );
        }),
    );

    suite.effect(
        'sends the request as UTF-8 JSON naming each language without its extensions',
        Effect.fnUntraced(function* () {
            const { vision, text } = yield* answering([]);
            yield* vision.recognizeText(IMAGE, { languages: [new Intl.Locale('en-US-u-nu-latn')], words: ['Größe'], level: 'Fast' });
            assert.deepStrictEqual(
                text.mock.calls.map(([, request, length]) => {
                    assertInstanceOf(request, Buffer);
                    return decodeRequest(request.toString('utf-8', 0, Number(length)));
                }),
                [{ languages: ['en-US'], words: ['Größe'], level: 'Fast' }],
            );
        }),
    );

    suite.effect(
        'waits past a pending status for the reply',
        Effect.fnUntraced(function* () {
            const { vision, copied, closed, job } = yield* answering([LINE], [darwin_vision_status_pending, darwin_vision_status_ready]);
            const lines = yield* vision.recognizeText(IMAGE, textRequest);
            assert.deepStrictEqual(
                lines.map(({ text, confidence }) => ({ text, confidence })),
                [{ text: 'Cell', confidence: 0.72 }],
            );
            assert.strictEqual(copied.mock.calls.length, 2);
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
        }),
    );

    suite.effect.each([
        { name: 'an unsupported request', reply: { $error: { _tag: 'DarwinExportsError', reason: 'unsupported', values: ['tlh'], message: 'unsupported language' } }, statuses: [darwin_vision_status_ready], tag: 'BadArgument' },
        { name: 'a malformed request', reply: { $error: { _tag: 'DarwinExportsError', reason: 'malformed', values: [], message: 'bad request' } }, statuses: [darwin_vision_status_ready], tag: 'InvalidData' },
        { name: 'a Vision failure', reply: { $error: { _tag: 'DarwinExportsError', reason: 'vision', values: [], message: 'vision failed' } }, statuses: [darwin_vision_status_ready], tag: 'Unknown' },
        { name: 'a reply of another shape', reply: [{ text: 'Cell' }], statuses: [darwin_vision_status_ready], tag: 'InvalidData' },
        { name: 'a failed status', reply: [], statuses: [darwin_vision_status_failed], tag: 'InvalidData' },
        { name: 'a notification stream ending early', reply: [], statuses: [], tag: 'InvalidData' },
    ])(
        'reports $name as $tag and closes the request',
        Effect.fnUntraced(function* ({ reply, statuses, tag }) {
            const { vision, closed, job } = yield* answering(reply, statuses);
            const failed = yield* Effect.flip(vision.recognizeText(IMAGE, { languages: [ENGLISH], words: [], level: 'Accurate' }));
            assert.strictEqual(failed.reason._tag, tag);
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
        }),
    );

    suite.effect(
        'interrupts its caller when Vision cancels the request',
        Effect.fnUntraced(function* () {
            const { vision } = yield* answering({ $error: { _tag: 'DarwinExportsError', reason: 'cancelled', values: [], message: 'cancelled' } });
            const exit = yield* Effect.exit(vision.recognizeText(IMAGE, { languages: [ENGLISH], words: [], level: 'Accurate' }));
            assert.isTrue(Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause));
        }),
    );

    suite.effect(
        'closes a request still pending at its deadline',
        Effect.fnUntraced(function* () {
            const { vision, closed, job } = yield* answering({ documents: [] }, [], Stream.never);
            const pending = yield* vision.recognizeDocument(IMAGE, { languages: [ENGLISH], words: [], timeout: '1 second' }).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* TestClock.adjust('999 millis');
            assertUndefined(pending.pollUnsafe());
            yield* TestClock.adjust('1 millis');
            assert.strictEqual((yield* Fiber.join(pending)).reason._tag, 'TimedOut');
            assert.deepStrictEqual(closed.mock.calls, [[job]]);
        }),
    );

    suite.effect(
        'projects a document into headings, lists, tables, and the paragraphs none of them hold',
        Effect.fnUntraced(function* () {
            const mixed = { transcript: 'Cell Tail', lines: [{ ...LINE, text: 'Cell Tail', words: [...LINE.words, { text: 'Tail', quad: { upperLeft: [16, 3], upperRight: [19, 3], lowerLeft: [16, 7], lowerRight: [19, 7] } }] }] };
            const loose = { upperLeft: [0, 8], upperRight: [10, 8], lowerLeft: [0, 10], lowerRight: [10, 10] };
            const recognized = yield* recognizing(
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
        'keeps a text line of readable words or its transcript and drops one blank or without a confidence',
        Effect.fnUntraced(function* () {
            const recognized = yield* recognizing({ request: 'Text', level: 'Fast', words: ['Cell'] }, [LINE, { text: 'noise', confidence: 0.2, quad: QUAD, words: [], languages: [] }, { text: '   ', confidence: 0.9, quad: QUAD, words: [], languages: [] }, { text: 'unscored', quad: QUAD, words: [], languages: [] }]);
            assert.deepStrictEqual(
                recognized.blocks.map(({ _tag }) => _tag),
                ['Paragraph', 'Paragraph'],
            );
            assert.deepStrictEqual(
                recognized.words.map(({ text, confidence }) => ({ text, confidence })),
                [
                    { text: 'Cell', confidence: 0.72 },
                    { text: 'noise', confidence: 0.2 },
                ],
            );
        }),
    );

    suite.effect.each([
        { reason: 'unsupported', expected: 'Unsupported' },
        { reason: 'vision', expected: 'Engine' },
    ])(
        'reports a Vision $reason failure to PDF recognition as $expected',
        Effect.fnUntraced(function* ({ reason, expected }) {
            const denied = yield* Effect.flip(recognizing({ request: 'Text' }, { $error: { _tag: 'DarwinExportsError', reason, values: [], message: 'refused' } }));
            assertInstanceOf(denied, PdfError);
            assert.deepStrictEqual<unknown>(denied.reason, { _tag: expected, engine: 'vision' });
        }),
    );
});
