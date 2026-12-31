import { Buffer } from 'node:buffer';
import { closeSync, openSync } from 'node:fs';
import { Socket, type SocketConstructorOpts } from 'node:net';
import { constants } from 'node:os';
import { assert, describe, it, layer, vi } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { Deferred, Effect, Exit, Fiber, Stream } from 'effect';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const CALL = { module: 'darwin', method: 'read', pathOrDescriptor: 17 };

const isolated = Effect.gen(function* () {
    const modules = yield* Ffi.scopedStack;
    vi.resetModules();
    modules.defer(() => {
        vi.resetModules();
    });
    return modules;
});

const descriptors = Effect.gen(function* () {
    const modules = yield* isolated;
    const rawClose = vi.fn<typeof closeSync>(closeSync);
    const adopted = yield* Deferred.make<Socket>();
    const closed = yield* Deferred.make<void>();
    modules.use(vi.doMock(import('node:fs'), async (original) => ({ ...(await original()), closeSync: rawClose })));
    modules.use(
        vi.doMock(import('node:net'), async (original) => ({
            ...(await original()),
            Socket: class extends Socket {
                constructor(options?: SocketConstructorOpts) {
                    super(options);
                    this.once('close', () => {
                        Deferred.doneUnsafe(closed, Effect.void);
                    });
                    Deferred.doneUnsafe(adopted, Effect.succeed(this));
                }
            },
        })),
    );
    const fresh = yield* Effect.promise(() => import('@rasm/darwin/ffi'));
    return { fresh, rawClose, adopted, closed };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ffi, () => {
    it('decodes unaligned native scalars and a bounded UTF-8 C string from a sliced view', () => {
        const bytes = Buffer.from('ffff80fed4fe60ea78563412efcdab8988a9cbedffffffff1032547698badcfe0000c0bf000000000000124068c3a900ff7f', 'hex');
        const decoded = Ffi.decodeStruct({
            signedByte: { offset: 0, type: 'i8' },
            unsignedByte: { offset: 1, type: 'u8' },
            signedShort: { offset: 2, type: 'i16' },
            unsignedShort: { offset: 4, type: 'u16' },
            signedInt: { offset: 6, type: 'i32' },
            unsignedInt: { offset: 10, type: 'u32' },
            signedLong: { offset: 14, type: 'i64' },
            unsignedLong: { offset: 22, type: 'u64' },
            single: { offset: 30, type: 'f32' },
            double: { offset: 34, type: 'f64' },
            text: { offset: 42, type: 'cstring', size: 5 },
        })(bytes.subarray(2));
        assert.deepStrictEqual(decoded, { signedByte: -128, unsignedByte: 254, signedShort: -300, unsignedShort: 60_000, signedInt: 305_419_896, unsignedInt: 2_309_737_967, signedLong: -305_419_896n, unsignedLong: 18_364_758_544_493_064_720n, single: -1.5, double: 4.5, text: 'hé' });
    });

    it('ends a C string at its field size or its first NUL and rejects fields outside the byte view', () => {
        const fields = { text: { offset: 1, type: 'cstring', size: 3 }, empty: { offset: 4, type: 'cstring', size: 2 }, marker: { offset: 6, type: 'u8' } } as const;
        const bytes = Buffer.from('!abc\0QX');
        assert.deepStrictEqual(Ffi.decodeStruct(fields)(bytes), { text: 'abc', empty: '', marker: 88 });
        const short = bytes.subarray(0, 3);
        assert.throws(() => {
            Ffi.decodeStruct({ scalar: { offset: 1, type: 'u32' } })(short);
        }, RangeError);
        assert.throws(() => {
            Ffi.decodeStruct({ text: fields.text })(short);
        }, RangeError);
    });

    it.effect.each([
        { rows: 'a table that keeps its size', sizes: [6, 6], content: 'abcdef' },
        { rows: 'a table that grew past the room left for one row', sizes: [2, 6, 6, 6], content: 'abcdef' },
        { rows: 'an empty table', sizes: [0, 0], content: '' },
    ])(
        'reads $rows whole',
        Effect.fnUntraced(function* ({ sizes, content }) {
            const pending = sizes.values();
            const readTable = vi.fn<(area: Buffer | null) => number>((area) => {
                const size = pending.next().value ?? 0;
                return area === null ? size : area.write('abcdef'.slice(0, size));
            });
            const rows = yield* Ffi.readRows(2, (area) => Effect.sync(() => readTable(area)), CALL);
            assert.deepStrictEqual({ content: rows.toString(), reads: readTable.mock.calls.length }, { content, reads: sizes.length });
        }),
    );

    it.effect(
        'names an enumeration member and refuses a value outside the enumeration',
        Effect.fnUntraced(function* () {
            assert.strictEqual(yield* Ffi.decodeEnum({ Idle: 1, Running: 7 }, 7, CALL), 'Running');
            const failure = yield* Effect.flip(Ffi.decodeEnum({ Idle: 1, Running: 7 }, 0, CALL));
            assert.include(failure.reason, { _tag: 'InvalidData', ...CALL });
            assert.match(failure.reason.message, /0 matches none of Idle or Running/v);
        }),
    );

    it.each([
        { group: sdk.enumerations.kern_return_t, code: 8, description: 'native failure', expected: 'native failure (KERN_NO_ACCESS)', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 8, description: undefined, expected: 'KERN_NO_ACCESS', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 3, description: 'native failure', expected: 'native failure (KERN_NO_SPACE)', tag: 'Unknown' },
        { group: sdk.enumerations.notify_status, code: 12_345, description: 'native failure', expected: 'native failure (12345)', tag: 'Unknown' },
    ] as const)('reports status $code as $tag, described as $expected', ({ group, code, description, expected, tag }) => {
        const error = Ffi.statusError(group, code, { ...CALL, description });
        assert.include(error.reason, { _tag: tag, ...CALL, description: expected });
    });

    it.effect(
        'closes a regular file once on failed socket adoption and releases its request',
        Effect.fnUntraced(function* () {
            const { fresh, rawClose, adopted } = yield* descriptors;
            const released = vi.fn<() => void>();
            const fd = openSync(new URL(import.meta.url), 'r');
            const acquired = Effect.acquireRelease(Effect.succeed({ fd }), () => Effect.sync(released));
            const failed = yield* fresh.Ffi.readDescriptor(CALL, acquired).pipe(Effect.scoped, Effect.flip);
            assert.include(failed.reason, { syscall: 'Socket', pathOrDescriptor: fd });
            assert.isFalse(yield* Deferred.isDone(adopted));
            assert.deepStrictEqual(rawClose.mock.calls, [[fd]]);
            assert.deepStrictEqual(released.mock.calls, [[]]);
        }),
    );

    it.effect.each(['EOF', 'failure', 'timeout'] as const)(
        'leaves the reader to its socket on %s and releases the request once',
        Effect.fnUntraced(function* (end) {
            const { ffi } = yield* Ffi.make;
            const { functions } = yield* Effect.acquireDisposable(Effect.sync(() => ffi.dlopen(null, { pipe: { arguments: ['pointer'], return: 'i32' } })));
            const { fresh, rawClose, adopted, closed } = yield* descriptors;
            const writers = yield* Ffi.scopedStack;
            const pipe = Int32Array.of(-1, -1);
            assert.strictEqual(functions.pipe(pipe), 0);
            const [fd = -1, writer = -1] = pipe;
            writers.adopt(writer, closeSync);
            const release = vi.fn<() => void>();
            const copy = vi.fn<() => void>();
            const request = Effect.acquireRelease(Effect.succeed({ fd }), () => Effect.sync(release));
            const reading = yield* fresh.Ffi.readDescriptor(CALL, request).pipe(
                Effect.flatMap(({ bytes }) => Stream.runDrain(bytes)),
                Effect.andThen(Effect.sync(copy)),
                Effect.scoped,
                Effect.timeout('1 second'),
                Effect.result,
                Effect.forkChild({ startImmediately: true }),
            );
            const socket = yield* Deferred.await(adopted);
            yield* end === 'timeout' ? TestClock.adjust('1 second') : Effect.sync(() => (end === 'failure' ? socket.destroy(new Error('read refused')) : writers.dispose()));
            const result = yield* Fiber.join(reading);
            yield* Deferred.await(closed);
            assert.strictEqual(result._tag, end === 'EOF' ? 'Success' : 'Failure');
            assert.deepStrictEqual(copy.mock.calls, end === 'EOF' ? [[]] : []);
            assert.deepStrictEqual(release.mock.calls, [[]]);
            assert.deepStrictEqual(rawClose.mock.calls, []);
        }),
    );

    it.effect(
        'ignores an errno an earlier call left',
        Effect.fnUntraced(function* () {
            const { ffi, functions, checkErrno } = yield* Ffi.make;
            ffi.setInt32(functions.__error(), 0, constants.errno.ENOENT);
            assert.strictEqual(yield* checkErrno(CALL, () => 0), 0);
        }),
    );

    it.effect(
        'keeps the errno of a failed call past the native calls that follow it',
        Effect.fnUntraced(function* () {
            const { ffi, functions, checkErrno } = yield* Ffi.make;
            const slot = functions.__error();
            const failure = yield* Effect.flip(
                checkErrno(CALL, () => {
                    ffi.setInt32(slot, 0, constants.errno.EACCES);
                    vi.spyOn(functions, '__error').mockImplementation(() => {
                        ffi.setInt32(slot, 0, constants.errno.ENOMEM);
                        return slot;
                    });
                    return -1;
                }),
            );
            assert.include(failure.reason, { _tag: 'PermissionDenied', ...CALL });
        }),
    );

    it.effect(
        'takes a call returning 0 as done whatever errno holds, unless its caller counts 0 as a failure',
        Effect.fnUntraced(function* () {
            const { ffi, functions, checkErrno } = yield* Ffi.make;
            const run = () => {
                ffi.setInt32(functions.__error(), 0, constants.errno.ENOENT);
                return 0;
            };
            assert.strictEqual(yield* checkErrno(CALL, run), 0);
            const failure = yield* Effect.flip(checkErrno(CALL, run, (result, errno) => result <= 0 && errno !== 0));
            assert.include(failure.reason, { _tag: 'NotFound', ...CALL });
        }),
    );

    it.effect(
        'returns a negative result its caller does not count as a failure',
        Effect.fnUntraced(function* () {
            const { checkErrno } = yield* Ffi.make;
            const result = yield* checkErrno(
                CALL,
                () => -1,
                () => false,
            );
            assert.strictEqual(result, -1);
        }),
    );

    it.effect(
        'refuses an argument node:ffi cannot pass and leaves any other throw a defect',
        Effect.fnUntraced(function* () {
            const { functions, checkErrno } = yield* Ffi.make;
            const argumentError = yield* Effect.flip(checkErrno(CALL, () => functions.strdup('cut\0short')));
            assert.include(argumentError.reason, { _tag: 'BadArgument', module: CALL.module, method: CALL.method });
            const thrown = new TypeError('not of node:ffi');
            const exit = yield* Effect.exit(
                checkErrno(CALL, () => {
                    throw thrown;
                }),
            );
            assert.deepStrictEqual(exit, Exit.die(thrown));
        }),
    );

    it.effect(
        'fails a Mach call on any status but KERN_SUCCESS',
        Effect.fnUntraced(function* () {
            const { checkMach } = yield* Ffi.make;
            assert.strictEqual(yield* checkMach(CALL, () => 0), 0);
            const error = yield* Effect.flip(checkMach(CALL, () => 2));
            assert.include(error.reason, { _tag: 'PermissionDenied', ...CALL });
            assert.include(error.reason.message, 'KERN_PROTECTION_FAILURE');
        }),
    );
});

it.effect(
    'reuses the bundled install name without a package path and closes system images per scope',
    Effect.fnUntraced(function* () {
        const system = sdk.symbols.kCFBooleanTrue;
        const opened = vi.fn<(image: string) => void>();
        const closed = vi.fn<(image: string) => void>();
        const modules = yield* isolated;
        modules.use(vi.doMock(import('node:module'), async (original) => ({ ...(await original()), findPackageJSON: () => undefined })));
        modules.use(
            vi.doMock('node:ffi', () => ({
                DynamicLibrary: class {
                    readonly image: string;

                    constructor(image: string) {
                        this.image = image;
                        opened(image);
                    }

                    getFunction(name: string) {
                        assert.strictEqual(this.image, '@rpath/libDarwinExports.dylib');
                        assert.strictEqual(name, 'darwin_low_power_mode_read');
                        return () => 1;
                    }
                    getSymbol(name: string) {
                        assert.strictEqual(this.image, system);
                        assert.strictEqual(name, 'kCFBooleanTrue');
                        return 7n;
                    }
                    [Symbol.dispose]() {
                        closed(this.image);
                    }
                },
            })),
        );
        const fresh = yield* Effect.promise(() => import('@rasm/darwin/ffi'));
        const use = Effect.scoped(
            Effect.gen(function* () {
                const { functions, symbols } = yield* fresh.Ffi.make;
                assert.strictEqual(functions.darwin_low_power_mode_read(), 1);
                assert.strictEqual(symbols.kCFBooleanTrue(), 7n);
            }),
        );
        yield* use;
        assert.deepStrictEqual(closed.mock.calls, [[system]]);
        yield* use;
        assert.deepStrictEqual(opened.mock.calls, [['@rpath/libDarwinExports.dylib'], [system], [system]]);
        assert.deepStrictEqual(closed.mock.calls, [[system], [system]]);
    }),
);

layer(Ffi.layer)('Ffi of Core Foundation values', (suite) => {
    suite.effect.each([-9_223_372_036_854_775_809n, 18_446_744_073_709_551_616n])(
        'refuses integer %s outside 64 bits instead of truncating it',
        Effect.fnUntraced(function* (value) {
            const cf = yield* Ffi;
            const stack = yield* Ffi.scopedStack;
            const failure = yield* cf.createValue(value, stack).pipe(Effect.fromResult, Effect.flip);
            assert.include(failure.reason, { _tag: 'BadArgument', method: 'createValue' });
        }),
    );

    suite.effect(
        'renames the dictionary keys it is given and keeps the others',
        Effect.fnUntraced(function* () {
            const cf = yield* Ffi;
            const stack = yield* Ffi.scopedStack;
            const dict = yield* Effect.fromResult(cf.createValue({ code: -12, name: '東京', extra: true }, stack));
            assert.deepStrictEqual(yield* cf.readDictionary(dict, { count: 'code', label: 'name', missing: 'absent' }, CALL), { count: -12, label: '東京', extra: true });
        }),
    );

    suite.effect(
        'takes no value from a null reference',
        Effect.fnUntraced(function* () {
            const cf = yield* Ffi;
            const stack = yield* Ffi.scopedStack;
            assertNone(cf.adopt(stack, 0n));
            assertNone(cf.readValue(0n));
            const failure = yield* cf.create(stack, CALL, cf.functions.CFURLCreateFromFileSystemRepresentation, null, Buffer.alloc(0), 0, 0).pipe(Effect.fromResult, Effect.flip);
            assert.include(failure.reason, { _tag: 'Unknown', ...CALL, syscall: 'CFURLCreateFromFileSystemRepresentation' });
            assert.strictEqual((yield* Effect.flip(cf.readDictionary(0n, {}, CALL))).reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'refuses to read an array as a dictionary',
        Effect.fnUntraced(function* () {
            const cf = yield* Ffi;
            const stack = yield* Ffi.scopedStack;
            const array = yield* Effect.fromResult(cf.createValue(['text', 42], stack));
            assert.strictEqual((yield* Effect.flip(cf.readDictionary(array, {}, CALL))).reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'calls a function its caller declares',
        Effect.fnUntraced(function* () {
            const { bind } = yield* Ffi;
            const { labs } = bind({ labs: { symbol: 'labs', image: '/usr/lib/libSystem.B.dylib', arguments: ['i64'], return: 'i64' } } as const);
            assert.strictEqual(labs(-9_007_199_254_740_993n), 9_007_199_254_740_993n);
        }),
    );
});
