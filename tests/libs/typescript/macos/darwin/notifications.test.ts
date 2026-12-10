import { Buffer } from 'node:buffer';
import { writeSync } from 'node:fs';
import { assert, describe, expect, it, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { Notifications } from '@rasm/darwin/notifications';
import { Effect, Number, Result, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIRST = 'fixture.first';
const SECOND = 'fixture.second';
const FIRST_TOKEN = 0x01_02_03_04;
const SECOND_TOKEN = 0x05_06_07_08;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fixture = Effect.gen(function* () {
    const native = yield* Ffi.make;
    const { functions } = native;
    vi.spyOn(functions, 'notify_register_check').mockImplementation((_name, token) => {
        assertInstanceOf(token, Int32Array);
        token.set([91]);
        return 0;
    });
    const canceled = vi.spyOn(functions, 'notify_cancel').mockReturnValue(0);
    const service = yield* Notifications.make.pipe(Effect.provideService(Ffi, native));
    return { native, functions, service, canceled };
});

const socketFixture = Effect.gen(function* () {
    const { native, functions, service, canceled } = yield* fixture;
    const pair = yield* Effect.acquireRelease(
        Effect.sync(() => {
            using libc = new native.ffi.DynamicLibrary(null);
            const sockets = Int32Array.of(-1, -1);
            assert.strictEqual(libc.getFunction('socketpair', { arguments: ['i32', 'i32', 'i32', 'pointer'], return: 'i32' })(1, 1, 0, sockets), 0);
            return sockets;
        }),
        (sockets) =>
            Effect.sync(() => {
                using libc = new native.ffi.DynamicLibrary(null);
                const close = libc.getFunction('close', { arguments: ['i32'], return: 'i32' });
                sockets.forEach((fd) => assert.strictEqual(close(fd), 0));
            }),
    );
    const [read = -1, write = -1] = pair;
    const registered = vi.spyOn(functions, 'notify_register_file_descriptor').mockImplementation((name, descriptor, _flags, token) => {
        assertInstanceOf(descriptor, Int32Array);
        assertInstanceOf(token, Int32Array);
        assert.oneOf(name, [FIRST, SECOND]);
        descriptor.set([read]);
        token.set([name === FIRST ? FIRST_TOKEN : SECOND_TOKEN]);
        return 0;
    });
    return {
        service,
        canceled,
        registered,
        emit: (hex: string) =>
            Effect.sync(() => {
                const bytes = Buffer.from(hex, 'hex');
                assert.strictEqual(writeSync(write, bytes), bytes.length);
            }),
        finish: Effect.sync(() => {
            using libc = new native.ffi.DynamicLibrary(null);
            assert.strictEqual(libc.getFunction('shutdown', { arguments: ['i32', 'i32'], return: 'i32' })(write, 1), 0);
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Darwin notifications', () => {
    it.live('registers and reads back a full unsigned state value, then cancels the token on scope exit', () =>
        Effect.gen(function* () {
            const { functions, service, canceled } = yield* fixture;
            const state = new BigUint64Array(1);
            vi.spyOn(functions, 'notify_get_state').mockImplementation((token, target) => {
                assert.strictEqual(token, 91);
                assertInstanceOf(target, BigUint64Array);
                target.set(state);
                return 0;
            });
            vi.spyOn(functions, 'notify_set_state').mockImplementation((token, value) => {
                assert.strictEqual(token, 91);
                state.set([BigInt(value)]);
                return 0;
            });
            vi.spyOn(functions, 'notify_check').mockImplementation((token, target) => {
                assert.strictEqual(token, 91);
                assertInstanceOf(target, Int32Array);
                target.set([2]);
                return 0;
            });
            const result = yield* Effect.scoped(
                Effect.gen(function* () {
                    const registration = yield* service.register(FIRST);
                    assert.strictEqual(yield* registration.state, 0n);
                    yield* registration.setState(0xfe_dc_ba_98_76_54_32_10n);
                    assert.strictEqual(canceled.mock.calls.length, 0);
                    return [yield* registration.state, yield* registration.check];
                }),
            );
            assert.deepStrictEqual(result, [0xfe_dc_ba_98_76_54_32_10n, true]);
            assert.deepStrictEqual(canceled.mock.calls, [[91]]);
        }),
    );

    it.live('rejects a successful native state write whose read-back did not change', () =>
        Effect.gen(function* () {
            const { functions, service, canceled } = yield* fixture;
            vi.spyOn(functions, 'notify_set_state').mockReturnValue(0);
            vi.spyOn(functions, 'notify_get_state').mockImplementation((_token, target) => {
                assertInstanceOf(target, BigUint64Array);
                target.set([13n]);
                return 0;
            });
            const error = yield* Effect.gen(function* () {
                const registration = yield* service.register(FIRST);
                yield* registration.setState(14n);
            }).pipe(Effect.scoped, Effect.flip);
            assert.include(error.reason, { _tag: 'PermissionDenied', method: 'setState', pathOrDescriptor: FIRST });
            assert.deepStrictEqual(canceled.mock.calls, [[91]]);
        }),
    );

    it.live.each([
        { delivered: true, expected: Result.succeed<void>(undefined) },
        { delivered: false, expected: Result.fail({ _tag: 'PermissionDenied', method: 'post', pathOrDescriptor: FIRST }) },
    ])('verifies actual post delivery ($delivered) even if notify_post returns success', ({ delivered, expected }) =>
        Effect.gen(function* () {
            const { functions, service, canceled } = yield* fixture;
            const post = vi.spyOn(functions, 'notify_post').mockReturnValue(0);
            vi.spyOn(functions, 'notify_get_state').mockImplementation((_token, target) => {
                assertInstanceOf(target, BigUint64Array);
                target.set([9n]);
                return 0;
            });
            vi.spyOn(functions, 'notify_check').mockImplementation((_token, target) => {
                assertInstanceOf(target, Int32Array);
                target.set([post.mock.calls.length > 0 && delivered ? 1 : 0]);
                return 0;
            });
            const result = yield* Effect.result(service.post(FIRST));

            expect(Result.mapError(result, ({ reason }) => ({ _tag: reason._tag, method: reason.method, pathOrDescriptor: 'pathOrDescriptor' in reason ? reason.pathOrDescriptor : undefined }))).toStrictEqual(expected);

            assert.deepStrictEqual(post.mock.calls, [[FIRST]]);
            assert.deepStrictEqual(canceled.mock.calls, [[91]]);
        }),
    );

    it.live('decodes big-endian tokens across a partial first frame and a coalesced later frame, deduplicating subscriber names', () =>
        Effect.gen(function* () {
            const { service, emit, finish, registered, canceled } = yield* socketFixture;
            const received = yield* Effect.scoped(
                Effect.gen(function* () {
                    const stream = yield* service.watch([FIRST, SECOND, FIRST]);
                    yield* emit('010203040506');
                    return yield* Stream.runCollect(stream.pipe(Stream.tap((name) => emit('070805060708').pipe(Effect.andThen(finish), Effect.when(Effect.succeed(name === FIRST)), Effect.asVoid))));
                }),
            );
            assert.deepStrictEqual(received, [FIRST, SECOND, SECOND]);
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

    it.live.each([
        { frame: '010203', reason: 'UnexpectedEof' },
        { frame: '11223344', reason: 'InvalidData' },
    ] as const)('fails a malformed notification frame ($reason)', ({ frame, reason }) =>
        Effect.gen(function* () {
            const { service, emit, finish, canceled } = yield* socketFixture;
            const failure = yield* Effect.gen(function* () {
                const stream = yield* service.watch([FIRST, SECOND]);
                yield* emit(frame);
                yield* finish;
                return yield* Stream.runCollect(stream);
            }).pipe(Effect.scoped, Effect.flip);
            assert.include(failure.reason, { _tag: reason, method: 'watch', syscall: 'read' });
            assert.deepStrictEqual(canceled.mock.calls.map(([token]) => token).toSorted(Number.Order), [91, 91, FIRST_TOKEN, SECOND_TOKEN]);
        }),
    );
});
