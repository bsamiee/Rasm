import { Buffer } from 'node:buffer';
import { closeSync, writeSync } from 'node:fs';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { Notifications } from '@rasm/darwin/notifications';
import { Effect, Layer, Number, Result, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIRST = 'org.example.first';
const SECOND = 'org.example.second';
const FIRST_TOKEN = 0x01_02_03_04;
const SECOND_TOKEN = 0x05_06_07_08;

// --- [OPERATIONS] ----------------------------------------------------------------------

const registering = Effect.gen(function* () {
    const [native, notifications] = yield* Effect.all([Ffi, Notifications]);
    vi.spyOn(native.functions, 'notify_register_check').mockImplementation((_name, token) => {
        assertInstanceOf(token, Int32Array);
        token.set([91]);
        return 0;
    });
    const canceled = vi.spyOn(native.functions, 'notify_cancel').mockReturnValue(0);
    return { ...native, notifications, canceled };
});

const connected = Effect.gen(function* () {
    const { ffi, functions, notifications, canceled } = yield* registering;
    const { functions: libc } = yield* Effect.acquireDisposable(Effect.sync(() => ffi.dlopen(null, { socketpair: { arguments: ['i32', 'i32', 'i32', 'pointer'], return: 'i32' }, shutdown: { arguments: ['i32', 'i32'], return: 'i32' } })));
    const [read = -1, write = -1] = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const sockets = Int32Array.of(-1, -1);
            assert.strictEqual(libc.socketpair(1, 1, 0, sockets), 0);
            return sockets;
        }),
        (sockets) =>
            Effect.sync(() => {
                sockets.forEach((descriptor) => {
                    closeSync(descriptor);
                });
            }),
    );
    const registered = vi.spyOn(functions, 'notify_register_file_descriptor').mockImplementation((name, descriptor, _flags, token) => {
        assertInstanceOf(descriptor, Int32Array);
        assertInstanceOf(token, Int32Array);
        descriptor.set([read]);
        token.set([name === FIRST ? FIRST_TOKEN : SECOND_TOKEN]);
        return 0;
    });
    return {
        notifications,
        canceled,
        registered,
        emit: (hex: string) =>
            Effect.sync(() => {
                const bytes = Buffer.from(hex, 'hex');
                assert.strictEqual(writeSync(write, bytes), bytes.length);
            }),
        finish: Effect.sync(() => {
            assert.strictEqual(libc.shutdown(write, 1), 0);
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effect(Notifications, Notifications.make).pipe(Layer.provideMerge(Layer.effect(Ffi, Ffi.make))))('Notifications', (suite) => {
    suite.effect(
        'reads back all 64 bits of a state it sets',
        Effect.fnUntraced(function* () {
            const { functions, notifications } = yield* registering;
            const held = new BigUint64Array(1);
            vi.spyOn(functions, 'notify_get_state').mockImplementation((token, state) => {
                assert.strictEqual(token, 91);
                assertInstanceOf(state, BigUint64Array);
                state.set(held);
                return 0;
            });
            vi.spyOn(functions, 'notify_set_state').mockImplementation((token, state) => {
                assert.strictEqual(token, 91);
                held.set([BigInt(state)]);
                return 0;
            });
            const { state, setState } = yield* notifications.register(FIRST);
            yield* setState(0xfe_dc_ba_98_76_54_32_10n);
            assert.strictEqual(yield* state, 0xfe_dc_ba_98_76_54_32_10n);
        }),
    );

    suite.effect.each([
        { changed: 0, expected: false },
        { changed: 2, expected: true },
    ])(
        'reads a check of $changed as $expected',
        Effect.fnUntraced(function* ({ changed, expected }) {
            const { functions, notifications } = yield* registering;
            vi.spyOn(functions, 'notify_check').mockImplementation((_token, check) => {
                assertInstanceOf(check, Int32Array);
                check.set([changed]);
                return 0;
            });
            const { check } = yield* notifications.register(FIRST);
            assert.strictEqual(yield* check, expected);
        }),
    );

    suite.effect(
        'holds its token until its scope closes',
        Effect.fnUntraced(function* () {
            const { notifications, canceled } = yield* registering;
            const open = yield* notifications.register(FIRST).pipe(
                Effect.map(() => canceled.mock.calls.length),
                Effect.scoped,
            );
            assert.strictEqual(open, 0);
            assert.deepStrictEqual(canceled.mock.calls, [[91]]);
        }),
    );

    suite.effect(
        'refuses a state write notifyd accepts without applying',
        Effect.fnUntraced(function* () {
            const { functions, notifications } = yield* registering;
            vi.spyOn(functions, 'notify_set_state').mockReturnValue(0);
            vi.spyOn(functions, 'notify_get_state').mockImplementation((_token, state) => {
                assertInstanceOf(state, BigUint64Array);
                state.set([13n]);
                return 0;
            });
            const { setState } = yield* notifications.register(FIRST);
            const error = yield* Effect.flip(setState(14n));
            assert.include(error.reason, { _tag: 'PermissionDenied', method: 'setState', pathOrDescriptor: FIRST });
        }),
    );

    suite.effect.each([
        { delivered: true, outcome: 'delivered' },
        { delivered: false, outcome: 'PermissionDenied' },
    ])(
        'reports a post notifyd accepts as $outcome',
        Effect.fnUntraced(function* ({ delivered, outcome }) {
            const { functions, notifications, canceled } = yield* registering;
            const posted = vi.spyOn(functions, 'notify_post').mockReturnValue(0);
            vi.spyOn(functions, 'notify_get_state').mockReturnValue(0);
            vi.spyOn(functions, 'notify_check').mockImplementation((_token, check) => {
                assertInstanceOf(check, Int32Array);
                check.set([delivered && posted.mock.calls.length > 0 ? 1 : 0]);
                return 0;
            });
            const result = yield* Effect.result(notifications.post(FIRST));
            assert.strictEqual(Result.match(result, { onSuccess: () => 'delivered', onFailure: ({ reason }) => reason._tag }), outcome);
            assert.deepStrictEqual(posted.mock.calls, [[FIRST]]);
            assert.deepStrictEqual(canceled.mock.calls, [[91]]);
        }),
    );

    suite.effect(
        'names each big-endian token across partial and joined reads',
        Effect.fnUntraced(function* () {
            const { notifications, emit, finish } = yield* connected;
            const posted = yield* notifications.watch([FIRST, SECOND]);
            yield* emit('010203040506');
            const received = yield* Stream.runCollect(posted.pipe(Stream.tap((name) => (name === FIRST ? Effect.andThen(emit('070805060708'), finish) : Effect.void))));
            assert.deepStrictEqual(received, [FIRST, SECOND, SECOND]);
        }),
    );

    suite.effect(
        'registers each watched name once on one shared descriptor',
        Effect.fnUntraced(function* () {
            const { notifications, registered, canceled } = yield* connected;
            yield* notifications.watch([FIRST, SECOND, FIRST]).pipe(Effect.asVoid, Effect.scoped);
            assert.deepStrictEqual(
                registered.mock.calls.map(([name, , flags]) => [name, flags]),
                [
                    [FIRST, 0],
                    [SECOND, 1],
                ],
            );
            assert.deepStrictEqual(canceled.mock.calls.map(([token]) => token).toSorted(Number.Order), [91, 91, FIRST_TOKEN, SECOND_TOKEN]);
        }),
    );

    suite.effect.each([
        { name: 'ending inside a token', frame: '010203', tag: 'UnexpectedEof' },
        { name: 'holding an unknown token', frame: '11223344', tag: 'InvalidData' },
    ] as const)(
        'fails a stream $name as $tag',
        Effect.fnUntraced(function* ({ frame, tag }) {
            const { notifications, emit, finish } = yield* connected;
            const posted = yield* notifications.watch([FIRST, SECOND]);
            yield* emit(frame);
            yield* finish;
            const failure = yield* posted.pipe(Stream.runCollect, Effect.flip);
            assert.include(failure.reason, { _tag: tag, method: 'watch', syscall: 'read' });
        }),
    );
});
