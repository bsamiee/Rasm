import { Buffer } from 'node:buffer';
import { assert, expect, it } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Vision } from '@rasm/darwin/frameworks/vision';
import { VisionRecognizer } from '@rasm/darwin/frameworks/vision-recognizer';
import { Host } from '@rasm/darwin/host';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { sdk } from '@rasm/darwin/sdk';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { Raster } from '@rasm/pdf/content/raster';
import { Document } from '@rasm/pdf/document';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { ByteSize, Context, Effect, Layer, Result, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGLISH = new Intl.Locale('en-US');
const UNSUPPORTED = new Intl.Locale('tlh');
const TEXT = 'ORANGE PLANT';
const IMAGE = { data: new Uint8ClampedArray(20 * 10 * 4).fill(255), width: 20, height: 10, resolution: { x: 72, y: 72 } };
const QUAD = { upperLeft: [2, 3], upperRight: [15, 3], lowerLeft: [2, 7], lowerRight: [15, 7] };
const LINE = { text: 'Cell', quad: QUAD, words: [{ text: 'Cell', quad: QUAD }], confidence: 0.72, languages: ['en'] };
const BOUNDS = [
    [2, 3],
    [13, 4],
];
const MIXED = { transcript: 'Cell Tail', lines: [{ ...LINE, text: 'Cell Tail', words: [...LINE.words, { text: 'Tail', quad: { upperLeft: [16, 3], upperRight: [19, 3], lowerLeft: [16, 7], lowerRight: [19, 7] } }] }] };
const TEXT_REGION = { transcript: 'Cell', bounds: BOUNDS, lines: [LINE] };
const CONTAINER = { text: TEXT_REGION, bounds: BOUNDS, paragraphs: [], tables: [], lists: [], barcodes: [] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderedText = Effect.gen(function* () {
    const engine = yield* Document.mupdf;
    const document = yield* Document.create();
    const font = yield* Document.acquire(() => new engine.Font('Helvetica'), 'text fixture font');
    const fontRef = document.addSimpleFont(font);
    const page = document.addPage([0, 0, 400, 170], 0, { Font: { F1: fontRef } }, `BT /F1 36 Tf 28 92 Td (${TEXT}) Tj ET`);
    document.insertPage(-1, page);
    const pixmap = yield* Raster.render({ document, index: 0 }, { resolution: 144, colorSpace: 'RGB' });
    const png = yield* Raster.encode(pixmap, { _tag: 'Png' });
    const image = yield* Document.acquire(() => new engine.Image(png), 'text fixture PNG');
    const decoded = yield* Document.acquire(() => image.toPixmap(), 'text fixture raster');
    return yield* Raster.bitmap(decoded);
}).pipe(Effect.scoped);

const withFfi = <A, E, R>(layer: Layer.Layer<A, E, R>, change: (native: Ffi['Service']) => Effect.Effect<Ffi['Service']>) => Layer.build(layer.pipe(Layer.provide(Layer.effect(Ffi, Ffi.make.pipe(Effect.flatMap(change))))));

const coreFoundation = Layer.effect(CoreFoundation, CoreFoundation.make);
const notifications = Layer.mergeAll(coreFoundation, Layer.effect(Notifications, Notifications.make), SecureRandom.layerWebCrypto);
const liveRecognition = Vision.make.pipe(Layer.effect(Vision), Layer.provide(notifications));

const recognizing = (options: typeof Recognizer.VisionOptions.Type, raw: unknown, request: unknown) =>
    withFfi(
        VisionRecognizer(options).pipe(Layer.provide(liveRecognition)),
        Effect.fnUntraced(function* (native) {
            const cf = yield* CoreFoundation.make.pipe(Effect.provideService(Ffi, native), Effect.orDie);
            const run = Object.assign(
                (...args: Parameters<Ffi['Service']['functions']['darwin_vision_text_start']>) => {
                    const [, encoded, count, notification] = args;
                    const payload = Schema.decodeUnknownSync(Schema.instanceOf(Buffer))(encoded);
                    assert.strictEqual(payload.byteLength, Number(count));
                    assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(payload.toString('utf-8')), request);
                    using stack = new DisposableStack();
                    const ref = Result.getOrThrow(cf.createValue(Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))(raw), stack));
                    assert.strictEqual(native.functions.notify_post(notification), sdk.enumerations.notify_status.NOTIFY_STATUS_OK);
                    return native.functions.CFRetain(ref);
                },
                { pointer: 0n },
            );
            const forbidden = Object.assign(
                (): never => {
                    throw new Error('Recognizer invoked wrong request');
                },
                { pointer: 0n },
            );
            return {
                ...native,
                functions: {
                    ...native.functions,
                    darwin_vision_text_start: options.request === 'Text' ? run : forbidden,
                    darwin_vision_document_start: options.request === 'Documents' ? run : forbidden,
                    darwin_vision_request_copy_result: Object.assign(
                        (...[job, output]: Parameters<Ffi['Service']['functions']['darwin_vision_request_copy_result']>) => {
                            Schema.decodeUnknownSync(Schema.instanceOf(BigUint64Array))(output).set([native.functions.CFRetain(job)]);
                            return sdk.enumerations.darwin_vision_status.darwin_vision_status_ready;
                        },
                        { pointer: 0n },
                    ),
                    darwin_vision_request_close: native.functions.CFRelease,
                },
            };
        }),
    ).pipe(Effect.map((context) => Context.get(context, Recognizer)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(liveRecognition.pipe(Layer.provide(Layer.effect(Ffi, Ffi.make))), { excludeTestServices: true })('Vision native image boundary', (suite) => {
    suite.effect(
        'recognizes rendered PNG text at its original image coordinates',
        Effect.fnUntraced(function* () {
            const image = yield* renderedText;
            const vision = yield* Vision;
            const lines = yield* vision.recognizeText(image, { languages: [ENGLISH], words: [], level: 'Accurate' });
            assert.deepStrictEqual(
                lines.map(({ text }) => text),
                [TEXT],
            );
            const line = lines.at(0);
            assert.isDefined(line);
            assert.deepStrictEqual(
                line.words.map(({ text }) => text),
                ['ORANGE', 'PLANT'],
            );
            assert.isDefined(line.quad);
            assert.isAbove(line.quad.upperLeft.x, 40);
            assert.isBelow(line.quad.upperLeft.x, 75);
            assert.isAbove(line.quad.lowerRight.x, 420);
            assert.isBelow(line.quad.lowerRight.x, image.width);
            assert.isAbove(line.quad.upperLeft.y, 50);
            assert.isBelow(line.quad.lowerRight.y, 170);
        }),
    );

    suite.effect.each([
        { width: 0, height: 8, data: new Uint8ClampedArray(0) },
        { width: 8, height: 0, data: new Uint8ClampedArray(0) },
        { width: 5, height: 4, data: new Uint8ClampedArray(60) },
    ])(
        'rejects invalid extent or channel count for $width × $height',
        Effect.fnUntraced(function* (image) {
            const vision = yield* Vision;
            const failed = yield* Effect.flip(vision.recognizeText(image, { languages: [ENGLISH], words: [], level: 'Fast' }));
            assert.strictEqual(failed.reason._tag, 'BadArgument');
        }),
    );

    suite.effect(
        'rejects unsupported document recognition languages',
        Effect.fnUntraced(function* () {
            const vision = yield* Vision;
            const denied = yield* Effect.flip(vision.recognizeDocument(IMAGE, { languages: [UNSUPPORTED], words: [] }));
            assert.strictEqual(denied.reason._tag, 'BadArgument');
        }),
    );
});

it.effect(
    'adapts document titles, lists, and inclusive row and column ranges into PDF recognition',
    Effect.fnUntraced(function* () {
        const recognizer = yield* recognizing(
            { request: 'Documents', words: ['Cell'] },
            {
                documents: [
                    {
                        ...CONTAINER,
                        text: MIXED,
                        paragraphs: [MIXED],
                        title: TEXT_REGION,
                        lists: [
                            {
                                bounds: BOUNDS,
                                items: [
                                    { marker: '1.', transcript: 'Cell', content: CONTAINER },
                                    { marker: '2.', transcript: 'Cell Cell', content: { ...CONTAINER, text: { ...TEXT_REGION, lines: [LINE, LINE] } } },
                                ],
                            },
                        ],
                        tables: [{ bounds: BOUNDS, cells: [{ rows: [2, 4], columns: [7, 8], content: CONTAINER }] }],
                    },
                ],
            },
            { languages: ['en-US'], words: ['Cell'] },
        );
        const recognition = yield* recognizer.recognize(IMAGE, { languages: [new Intl.Locale('en-US-u-nu-latn')] });
        const encoded = yield* Schema.encodeEffect(Recognition)(recognition);
        const expectedLine = {
            confidence: 0.72,
            words: [{ text: 'Cell', confidence: 0.72, quad: { upperLeft: { x: 2, y: 3 }, upperRight: { x: 15, y: 3 }, lowerLeft: { x: 2, y: 7 }, lowerRight: { x: 15, y: 7 } } }],
        } as const;
        assert.deepStrictEqual(encoded, {
            width: 20,
            height: 10,
            rotation: 0,
            blocks: [
                { _tag: 'Heading', level: 1, lines: [expectedLine] },
                { _tag: 'List', items: [[expectedLine], [expectedLine, expectedLine]] },
                { _tag: 'Table', cells: [{ row: 2, column: 7, rowSpan: 3, columnSpan: 2, header: false, bounds: { x: 2, y: 3, width: 13, height: 4 }, lines: [expectedLine] }] },
                { _tag: 'Paragraph', lines: [{ confidence: 0.72, words: [{ text: 'Tail', confidence: 0.72, quad: { upperLeft: { x: 16, y: 3 }, upperRight: { x: 19, y: 3 }, lowerLeft: { x: 16, y: 7 }, lowerRight: { x: 19, y: 7 } } }] }] },
            ],
        });
    }),
);

it.effect(
    'adapts text lines to paragraphs and keeps a transcript when word geometry is unavailable',
    Effect.fnUntraced(function* () {
        const recognizer = yield* recognizing(
            { request: 'Text', level: 'Fast', words: ['Cell'] },
            [
                { ...LINE, text: 'Cell', quad: QUAD },
                { text: 'noise', confidence: 0.2, quad: QUAD, words: [], languages: [] },
            ],
            { languages: ['en-US'], words: ['Cell'], level: 'Fast' },
        );
        const recognition = yield* recognizer.recognize(IMAGE, { languages: [ENGLISH] });
        assert.deepStrictEqual(
            recognition.blocks.map(({ _tag }) => _tag),
            ['Paragraph', 'Paragraph'],
        );
        assert.deepStrictEqual(
            recognition.words().map(({ text, confidence }) => ({ text, confidence })),
            [
                { text: 'Cell', confidence: 0.72 },
                { text: 'noise', confidence: 0.2 },
            ],
        );
    }),
);

it.effect(
    'translates an unsupported Vision locale into the recognizer error contract',
    Effect.fnUntraced(function* () {
        const recognizer = yield* recognizing({ request: 'Text' }, { $error: { _tag: 'DarwinExportsError', reason: 'unsupported', values: ['tlh'], message: 'unsupported language' } }, { languages: ['tlh'], words: [], level: 'Accurate' });
        const denied = yield* Effect.flip(recognizer.recognize(IMAGE, { languages: [UNSUPPORTED] }));
        assert.deepStrictEqual(denied.reason, { _tag: 'Unsupported', engine: 'vision' });
    }),
);

it.effect(
    'reports VM usage in bytes and maps each distinct paging counter',
    Effect.fnUntraced(function* () {
        const {
            fields,
            units: { vm_kernel_page_size: pages },
        } = sdk.structs.vm_statistics64;
        const context = yield* withFfi(KernelStatistics.pipe(Layer.provide(Layer.effect(Processes, Processes.make)), Layer.provide(coreFoundation)), (native) =>
            Effect.succeed({
                ...native,
                ffi: { ...native.ffi, getUint64: (pointer, offset = 0) => (pointer === 0n ? 4096n : native.ffi.getUint64(pointer, offset)) },
                symbols: { ...native.symbols, vm_kernel_page_size: () => 0n },
                functions: {
                    ...native.functions,
                    host_statistics64: Object.assign(
                        (...args: Parameters<Ffi['Service']['functions']['host_statistics64']>) => {
                            const [, flavor, output, count] = args;
                            assert.strictEqual(flavor, sdk.constants.HOST_VM_INFO64);
                            assert.deepStrictEqual(count, Uint32Array.of(sdk.constants.HOST_VM_INFO64_COUNT));
                            const buffer = Schema.decodeUnknownSync(Schema.instanceOf(Buffer))(output);
                            buffer.writeUInt32LE(27, pages.internal_page_count.offset);
                            buffer.writeUInt32LE(6, pages.purgeable_count.offset);
                            buffer.writeUInt32LE(11, pages.wire_count.offset);
                            buffer.writeUInt32LE(5, pages.compressor_page_count.offset);
                            buffer.writeBigUInt64LE(101n, fields.faults.offset);
                            buffer.writeBigUInt64LE(23n, fields.pageins.offset);
                            buffer.writeBigUInt64LE(37n, fields.pageouts.offset);
                            buffer.writeBigUInt64LE(17n, fields.swapins.offset);
                            buffer.writeBigUInt64LE(41n, fields.swapouts.offset);
                            return 0;
                        },
                        { pointer: 0n },
                    ),
                },
            }),
        );
        const counters = Context.get(context, OsCounters);
        const memory = yield* Effect.fromNullishOr(counters.memory).pipe(Effect.flatten);
        assert.deepStrictEqual(memory, { used: ByteSize.bytes(151_552n), paging: { faults: 101, pageins: 23, pageouts: 37, swapins: 17, swapouts: 41 } });
    }),
);

it.effect(
    'refuses NUL subsystems; skips disabled and invalid categories; sanitizes written text and closes owned handles',
    Effect.fnUntraced(function* () {
        const open = vi.fn<(...args: Parameters<Ffi['Service']['functions']['darwin_unified_log_open']>) => ReturnType<Ffi['Service']['functions']['darwin_unified_log_open']>>(() => 27n);
        const enabled = vi.fn<(...args: Parameters<Ffi['Service']['functions']['darwin_unified_log_is_enabled']>) => ReturnType<Ffi['Service']['functions']['darwin_unified_log_is_enabled']>>((_, severity) => (severity === sdk.constants.OS_LOG_TYPE_ERROR ? 1 : 0));
        const write = vi.fn<Ffi['Service']['functions']['darwin_unified_log_write']>();
        const close = vi.fn<Ffi['Service']['functions']['darwin_unified_log_close']>();
        const message = vi.fn<() => string>(() => 'alpha\0beta');
        yield* Effect.scoped(
            Effect.gen(function* () {
                const context = yield* withFfi(UnifiedLog, (native) =>
                    Effect.succeed({
                        ...native,
                        functions: {
                            ...native.functions,
                            darwin_unified_log_open: Object.assign(open, { pointer: 0n }),
                            darwin_unified_log_is_enabled: Object.assign(enabled, { pointer: 0n }),
                            darwin_unified_log_write: Object.assign(write, { pointer: 0n }),
                            darwin_unified_log_close: Object.assign(close, { pointer: 0n }),
                        },
                    }),
                );
                const log = Context.get(context, SystemLog);
                const refused = yield* Effect.flip(log.open('synthetic\0subsystem'));
                assert.strictEqual(refused.reason._tag, 'BadArgument');
                const put = yield* log.open('synthetic-subsystem');
                put('topic\0name', 'Error', message);
                put('topic', 'Info', message);
                put('topic', 'Error', message);
            }),
        );

        expect(open).toHaveBeenCalledExactlyOnceWith('synthetic-subsystem', 'topic');
        expect(enabled.mock.calls).toStrictEqual([
            [27n, sdk.constants.OS_LOG_TYPE_INFO],
            [27n, sdk.constants.OS_LOG_TYPE_ERROR],
        ]);
        expect(message).toHaveBeenCalledOnce();
        expect(write).toHaveBeenCalledExactlyOnceWith(27n, sdk.constants.OS_LOG_TYPE_ERROR, 'alpha\uFFFDbeta', sdk.enumerations.darwin_unified_log_privacy.darwin_unified_log_privacy_private);
        expect(close).toHaveBeenCalledExactlyOnceWith(27n);
    }),
);

it.effect(
    'combines native memory pressure and thermal level with the current power mode and load advisories',
    Effect.fnUntraced(function* () {
        const context = yield* withFfi(
            Layer.effect(Host, Host.make).pipe(Layer.provide(notifications)),
            Effect.fnUntraced(function* (native) {
                const cf = yield* CoreFoundation.make.pipe(Effect.provideService(Ffi, native), Effect.orDie);
                const { functions } = native;
                vi.spyOn(functions, 'sysctlbyname').mockImplementation((name, value) => {
                    assert.oneOf(name, ['kern.memorystatus_vm_pressure_level', 'kern.memorystatus_level']);
                    Schema.decodeUnknownSync(Schema.instanceOf(Int32Array))(value).set([name === 'kern.memorystatus_vm_pressure_level' ? 2 : 34]);
                    return 0;
                });
                vi.spyOn(functions, 'notify_register_check').mockImplementation((name, token) => {
                    assert.strictEqual(name, sdk.strings.notify.kOSThermalNotificationPressureLevelName);
                    Schema.decodeUnknownSync(Schema.instanceOf(Int32Array))(token).set([17]);
                    return 0;
                });
                vi.spyOn(functions, 'notify_get_state').mockImplementation((token, output) => {
                    assert.strictEqual(token, 17);
                    Schema.decodeUnknownSync(Schema.instanceOf(BigUint64Array))(output).set([2n]);
                    return 0;
                });
                vi.spyOn(functions, 'notify_cancel').mockReturnValue(0);
                vi.spyOn(functions, 'darwin_low_power_mode_read').mockReturnValue(1);
                vi.spyOn(functions, 'IOCopySystemLoadAdvisoryDetailed').mockImplementation(() => {
                    using stack = new DisposableStack();
                    return functions.CFRetain(Result.getOrThrow(cf.createValue({ cpu: 1, battery: 3 }, stack)));
                });
                return native;
            }),
        );
        const host = Context.get(context, Host);
        assert.deepStrictEqual(yield* host.pressure, { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 34 }, thermal: 'kOSThermalPressureLevelHeavy', advisory: { cpu: 'kIOSystemLoadAdvisoryLevelBad', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: true });
    }),
);
