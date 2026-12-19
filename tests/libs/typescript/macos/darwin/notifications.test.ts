import { closeSync, writeSync } from 'node:fs';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { Notifications } from '@rasm/darwin/notifications';
import { Effect, Layer, Number, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIRST = { name: 'org.example.first', token: 0x01_02_03_04 };
const SECOND = { name: 'org.example.second', token: 0x05_06_07_08 };
const TOKEN = 91;

// --- [OPERATIONS] ----------------------------------------------------------------------

const registering = Effect.gen(function* () {
    const [{ ffi, functions }, notifications] = yield* Effect.all([Ffi, Notifications]);
    vi.spyOn(functions, 'notify_register_check').mockImplementation((_name, token) => {
        assertInstanceOf(token, Int32Array);
        token.set([TOKEN]);
        return 0;
    });
    return { ffi, functions, notifications, canceled: vi.spyOn(functions, 'notify_cancel').mockReturnValue(0) };
});

const connected = Effect.gen(function* () {
    const { ffi, functions, notifications, canceled } = yield* registering;
    const { functions: libc } = yield* Effect.acquireDisposable(Effect.sync(() => ffi.dlopen(null, { socketpair: { arguments: ['i32', 'i32', 'i32', 'pointer'], return: 'i32' }, shutdown: { arguments: ['i32', 'i32'], return: 'i32' } })));
    const [read, write] = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const sockets = Int32Array.of(-1, -1);
            assert.strictEqual(libc.socketpair(1, 1, 0, sockets), 0);
            const [input = -1, output = -1] = sockets;
            return [input, output] as const;
        }),
        (sockets) => Effect.sync(() => sockets.forEach((descriptor) => closeSync(descriptor))),
    );
    const registered = vi.spyOn(functions, 'notify_register_file_descriptor').mockImplementation((name, descriptor, _flags, token) => {
        assertInstanceOf(descriptor, Int32Array);
        assertInstanceOf(token, Int32Array);
        descriptor.set([read]);
        token.set([name === FIRST.name ? FIRST.token : SECOND.token]);
        return 0;
    });
    return {
        notifications,
        canceled,
        registered,
        emit: (hex: string) =>
            Effect.sync(() => {
                const bytes = Uint8Array.fromHex(hex);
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
                assert.strictEqual(token, TOKEN);
                assertInstanceOf(state, BigUint64Array);
                state.set(held);
                return 0;
            });
            vi.spyOn(functions, 'notify_set_state').mockImplementation((token, state) => {
                assert.strictEqual(token, TOKEN);
                held.set([BigInt(state)]);
                return 0;
            });
            const { state, setState } = yield* notifications.register(FIRST.name);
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
            const { check } = yield* notifications.register(FIRST.name);
            assert.strictEqual(yield* check, expected);
        }),
    );

    suite.effect(
        'holds its token until its scope closes',
        Effect.fnUntraced(function* () {
            const { notifications, canceled } = yield* registering;
            const open = yield* notifications.register(FIRST.name).pipe(
                Effect.map(() => canceled.mock.calls.length),
                Effect.scoped,
            );
            assert.strictEqual(open, 0);
            assert.deepStrictEqual(canceled.mock.calls, [[TOKEN]]);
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
            const { setState } = yield* notifications.register(FIRST.name);
            const error = yield* Effect.flip(setState(14n));
            assert.include(error.reason, { _tag: 'PermissionDenied', method: 'setState', pathOrDescriptor: FIRST.name });
        }),
    );

    suite.effect.each([
        { before: 0, after: 2, outcome: 'delivered' },
        { before: 1, after: 0, outcome: { _tag: 'PermissionDenied', method: 'post', pathOrDescriptor: FIRST.name } },
    ] as const)(
        'uses the notification check after posting, with $before before and $after after',
        Effect.fnUntraced(function* ({ before, after, outcome }) {
            const { functions, notifications, canceled } = yield* registering;
            const posted = vi.spyOn(functions, 'notify_post').mockReturnValue(0);
            vi.spyOn(functions, 'notify_get_state').mockReturnValue(0);
            vi.spyOn(functions, 'notify_check').mockImplementation((token, check) => {
                assert.strictEqual(token, TOKEN);
                assertInstanceOf(check, Int32Array);
                check.set([posted.mock.calls.length === 0 ? before : after]);
                return 0;
            });
            const result = yield* Effect.match(notifications.post(FIRST.name), { onSuccess: () => 'delivered', onFailure: ({ reason }) => ({ _tag: reason._tag, method: reason.method, pathOrDescriptor: 'pathOrDescriptor' in reason ? reason.pathOrDescriptor : undefined }) });
            assert.deepStrictEqual(result, outcome);
            assert.deepStrictEqual(posted.mock.calls, [[FIRST.name]]);
            assert.deepStrictEqual(canceled.mock.calls, [[TOKEN]]);
        }),
    );

    suite.effect(
        'names each big-endian token across partial and joined reads',
        Effect.fnUntraced(function* () {
            const { notifications, emit, finish } = yield* connected;
            const posted = yield* notifications.watch([FIRST.name, SECOND.name]);
            yield* emit('010203040506');
            const received = yield* Stream.runCollect(posted.pipe(Stream.tap((name) => (name === FIRST.name ? Effect.andThen(emit('070805060708'), finish) : Effect.void))));
            assert.deepStrictEqual(received, [FIRST.name, SECOND.name, SECOND.name]);
        }),
    );

    suite.effect(
        'registers each watched name once on one shared descriptor',
        Effect.fnUntraced(function* () {
            const { notifications, registered, canceled } = yield* connected;
            yield* notifications.watch([FIRST.name, SECOND.name, FIRST.name]).pipe(Effect.asVoid, Effect.scoped);
            assert.deepStrictEqual(
                registered.mock.calls.map(([name, , flags]) => [name, flags]),
                [
                    [FIRST.name, 0],
                    [SECOND.name, 1],
                ],
            );
            assert.deepStrictEqual(canceled.mock.calls.map(([token]) => token).toSorted(Number.Order), [TOKEN, TOKEN, FIRST.token, SECOND.token]);
        }),
    );

    suite.effect.each([
        { name: 'ending inside a token', frame: '010203', tag: 'UnexpectedEof' },
        { name: 'holding an unknown token', frame: '11223344', tag: 'InvalidData' },
    ] as const)(
        'fails a stream $name as $tag',
        Effect.fnUntraced(function* ({ frame, tag }) {
            const { notifications, emit, finish } = yield* connected;
            const posted = yield* notifications.watch([FIRST.name, SECOND.name]);
            yield* emit(frame);
            yield* finish;
            const failure = yield* posted.pipe(Stream.runCollect, Effect.flip);
            assert.include(failure.reason, { _tag: tag, method: 'watch', syscall: 'read' });
        }),
    );
});
