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
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { ByteSize, Context, DateTime, Effect, Layer, Option, Result, Schema, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGLISH = new Intl.Locale('en-US');
const UNSUPPORTED = new Intl.Locale('tlh');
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
const PORTS = { task: 259, host: 2563, slot: 1n } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const withFfi = <A, E, R>(layer: Layer.Layer<A, E, R>, change: (native: Ffi['Service']) => Effect.Effect<Ffi['Service']>) => Layer.build(layer.pipe(Layer.provide(Layer.effect(Ffi, Ffi.make.pipe(Effect.flatMap(change))))));

const forbidden = Object.assign(
    (): never => {
        throw new Error('Vision started a request the test did not expect');
    },
    { pointer: 0n },
);
const refused = () => Effect.die(new Error('Vision reads its completion through watch alone'));

const coreFoundation = Layer.effect(CoreFoundation, CoreFoundation.make);
const notifications = Layer.mergeAll(coreFoundation, Layer.effect(Notifications, Notifications.make), SecureRandom.layerWebCrypto);
const signalled = Layer.mergeAll(coreFoundation, Layer.succeed(Notifications, { post: refused, register: refused, relay: refused, watch: (names) => Effect.succeed(Stream.fromIterable(names)) }), SecureRandom.layerWebCrypto);
const recognition = Vision.make.pipe(Layer.effect(Vision), Layer.provide(signalled));

const recognizing = (options: typeof Recognizer.VisionOptions.Type, raw: unknown, request: unknown) => {
    const imaged = vi.fn<(...args: Parameters<Ffi['Service']['functions']['CGImageCreate']>) => ReturnType<Ffi['Service']['functions']['CGImageCreate']>>();
    return withFfi(
        VisionRecognizer(options).pipe(Layer.provide(recognition)),
        Effect.fnUntraced(function* (native) {
            const cf = yield* CoreFoundation.make.pipe(Effect.provideService(Ffi, native), Effect.orDie);
            imaged.mockImplementation(native.functions.CGImageCreate);
            const run = Object.assign(
                (...args: Parameters<Ffi['Service']['functions']['darwin_vision_text_start']>) => {
                    const [, encoded, count] = args;
                    const payload = Schema.decodeUnknownSync(Schema.instanceOf(Buffer))(encoded);
                    assert.strictEqual(payload.byteLength, Number(count));
                    assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(payload.toString('utf-8')), request);
                    using stack = new DisposableStack();
                    return native.functions.CFRetain(Result.getOrThrow(cf.createValue(Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))(raw), stack)));
                },
                { pointer: 0n },
            );
            return {
                ...native,
                functions: {
                    ...native.functions,
                    CGImageCreate: Object.assign(imaged, { pointer: 0n }),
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
    ).pipe(Effect.map((context) => ({ recognizer: Context.get(context, Recognizer), imaged })));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { width: 0, height: 8, data: new Uint8ClampedArray(0) },
    { width: 8, height: 0, data: new Uint8ClampedArray(0) },
    { width: 5, height: 4, data: new Uint8ClampedArray(60) },
])(
    'rejects invalid extent or channel count for $width × $height before starting a request',
    Effect.fnUntraced(function* (image) {
        const context = yield* withFfi(recognition, (native) => Effect.succeed({ ...native, functions: { ...native.functions, darwin_vision_text_start: forbidden, darwin_vision_document_start: forbidden } }));
        const failed = yield* Effect.flip(Context.get(context, Vision).recognizeText(image, { languages: [ENGLISH], words: [], level: 'Fast' }));
        assert.strictEqual(failed.reason._tag, 'BadArgument');
    }),
);

it.effect(
    'hands Vision a 20 by 10 RGBA8 image and adapts document titles, lists, and inclusive row and column ranges into PDF recognition',
    Effect.fnUntraced(function* () {
        const { recognizer, imaged } = yield* recognizing(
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
        expect(imaged.mock.calls.map((args) => args.slice(0, 5))).toStrictEqual([[20, 10, 8, 32, 80]]);
        const expectedLine = { confidence: 0.72, words: [{ text: 'Cell', confidence: 0.72, quad: { upperLeft: { x: 2, y: 3 }, upperRight: { x: 15, y: 3 }, lowerLeft: { x: 2, y: 7 }, lowerRight: { x: 15, y: 7 } } }] } as const;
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
        const { recognizer } = yield* recognizing(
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
        const { recognizer } = yield* recognizing({ request: 'Text' }, { $error: { _tag: 'DarwinExportsError', reason: 'unsupported', values: ['tlh'], message: 'unsupported language' } }, { languages: ['tlh'], words: [], level: 'Accurate' });
        const denied = yield* Effect.flip(recognizer.recognize(IMAGE, { languages: [UNSUPPORTED] }));
        assert.deepStrictEqual(denied.reason, { _tag: 'Unsupported', engine: 'vision' });
    }),
);

it.effect(
    'reads VM usage in bytes through the host port it acquired, maps each paging counter, and returns the port to the task on close',
    Effect.fnUntraced(function* () {
        const {
            fields,
            units: { vm_kernel_page_size: pages },
        } = sdk.structs.vm_statistics64;
        const released = vi.fn<(...args: Parameters<Ffi['Service']['functions']['mach_port_deallocate']>) => ReturnType<Ffi['Service']['functions']['mach_port_deallocate']>>(() => 0);
        const processes = Layer.effect(
            Processes,
            Processes.make.pipe(Effect.map((held) => ({ ...held, instance: (pid: number) => Effect.succeed({ pid, started: DateTime.makeUnsafe(0), ppid: 1, pgid: pid, uid: 501, ruid: 501, rgid: 20, stat: 'SRUN' as const, comm: 'node', executable: Option.none<string>() }) }))),
        );
        const memory = yield* Effect.scoped(
            Effect.gen(function* () {
                const context = yield* withFfi(KernelStatistics.pipe(Layer.provide(processes), Layer.provide(signalled)), (native) =>
                    Effect.succeed({
                        ...native,
                        ffi: { ...native.ffi, getUint32: (pointer, offset = 0) => (pointer === PORTS.slot ? PORTS.task : native.ffi.getUint32(pointer, offset)), getUint64: (pointer, offset = 0) => (pointer === 0n ? 4096n : native.ffi.getUint64(pointer, offset)) },
                        symbols: { ...native.symbols, mach_task_self_: () => PORTS.slot, vm_kernel_page_size: () => 0n },
                        functions: {
                            ...native.functions,
                            mach_timebase_info: Object.assign(() => 0, { pointer: 0n }),
                            mach_host_self: Object.assign(() => PORTS.host, { pointer: 0n }),
                            mach_port_deallocate: Object.assign(released, { pointer: 0n }),
                            host_statistics64: Object.assign(
                                (...args: Parameters<Ffi['Service']['functions']['host_statistics64']>) => {
                                    const [host, flavor, output, count] = args;
                                    assert.strictEqual(host, PORTS.host);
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
                return yield* Effect.fromNullishOr(Context.get(context, OsCounters).memory).pipe(Effect.flatten);
            }),
        );
        assert.deepStrictEqual(memory, { used: ByteSize.bytes(151_552n), paging: { faults: 101, pageins: 23, pageouts: 37, swapins: 17, swapouts: 41 } });
        expect(released).toHaveBeenCalledExactlyOnceWith(PORTS.task, PORTS.host);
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
