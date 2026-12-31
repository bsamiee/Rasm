import { closeSync, writeSync } from 'node:fs';
import process from 'node:process';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { DarwinNotifications } from '@rasm/darwin/notifications';
import { sdk } from '@rasm/darwin/sdk';
import { Effect, Layer, Stream } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const FIRST = { name: 'org.example.first', token: 0x01_02_03_04 };
const SECOND = { name: 'org.example.second', token: 0x05_06_07_08 };
const SOURCE = 37n;
const TOKEN = 91;

const mockNotifications = Effect.gen(function* () {
    const [{ ffi, functions }, notifications] = yield* Effect.all([Ffi, DarwinNotifications]);
    vi.spyOn(functions, 'notify_register_check').mockImplementation((_name, token) => {
        assertInstanceOf(token, Int32Array);
        token.set([TOKEN]);
        return 0;
    });
    return { ffi, functions, notifications, canceled: vi.spyOn(functions, 'notify_cancel').mockReturnValue(0) };
});

const connectNotifications = Effect.gen(function* () {
    const { ffi, functions, notifications, canceled } = yield* mockNotifications;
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
    const registered = vi.spyOn(functions, 'notify_register_file_descriptor').mockImplementation((name, descriptor, flags, token) => {
        assertInstanceOf(descriptor, Int32Array);
        assertInstanceOf(token, Int32Array);
        assert.deepStrictEqual([descriptor[0], flags], name === FIRST.name ? [-1, 0] : [read, sdk.constants.NOTIFY_REUSE]);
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

// --- [TESTS] ---------------------------------------------------------------------------

layer(DarwinNotifications.layer, { excludeTestServices: true })('DarwinNotifications in the process-local namespace', (suite) => {
    suite.effect(
        'tells a registration once of each post, after telling it to look a first time',
        Effect.fnUntraced(function* () {
            const notifications = yield* DarwinNotifications;
            const name = `self.org.example.${process.pid}.check`;
            const { check } = yield* notifications.register(name);
            const quiet = yield* Effect.all([check, check]);
            yield* notifications.post(name);
            assert.deepStrictEqual([...quiet, ...(yield* Effect.all([check, check]))], [true, false, true, false]);
        }),
    );

    suite.effect(
        'gives every registration of a name all 64 bits of its state',
        Effect.fnUntraced(function* () {
            const notifications = yield* DarwinNotifications;
            const name = `self.org.example.${process.pid}.state`;
            const [writer, reader, other] = yield* Effect.all([notifications.register(name), notifications.register(name), notifications.register(`${name}.other`)]);
            yield* writer.setState(0xfe_dc_ba_98_76_54_32_10n);
            assert.deepStrictEqual(yield* Effect.all([reader.state, other.state]), [0xfe_dc_ba_98_76_54_32_10n, 0n]);
        }),
    );

    suite.effect.each([
        { subject: 'process 0', name: 'zero', relayed: { _tag: 'Process', pid: 0, events: ['DISPATCH_PROC_EXIT'] } },
        { subject: 'a process below 0', name: 'negative', relayed: { _tag: 'Process', pid: -1, events: ['DISPATCH_PROC_EXIT'] } },
        { subject: 'no level of memory pressure', name: 'none', relayed: { _tag: 'MemoryPressure', levels: [] } },
        { subject: 'a name holding a NUL', name: 'cut\0short', relayed: { _tag: 'MemoryPressure', levels: ['DISPATCH_MEMORYPRESSURE_WARN'] } },
    ] as const)(
        'refuses to relay $subject',
        Effect.fnUntraced(function* ({ name, relayed }) {
            const failure = yield* DarwinNotifications.use(({ relay }) => relay(`self.org.example.${process.pid}.${name}`, relayed)).pipe(Effect.flip);
            assert.include(failure.reason, { _tag: 'BadArgument', method: 'relay' });
        }),
    );

    suite.effect(
        'streams the posts of the names it watches in their order, each once',
        Effect.fnUntraced(function* () {
            const notifications = yield* DarwinNotifications;
            const first = `self.org.example.${process.pid}.first`;
            const second = `self.org.example.${process.pid}.second`;
            const posted = yield* notifications.watch([first, second, first]);
            yield* Effect.forEach([second, first, second], notifications.post);
            assert.deepStrictEqual(yield* posted.pipe(Stream.take(3), Stream.runCollect), [second, first, second]);
        }),
    );
});

layer(Layer.mergeAll(DarwinNotifications.layer, Ffi.layer))('DarwinNotifications of a scripted notifyd', (suite) => {
    suite.effect(
        'holds its token until its scope closes',
        Effect.fnUntraced(function* () {
            const { notifications, canceled } = yield* mockNotifications;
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
            const { functions, notifications } = yield* mockNotifications;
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

    suite.effect(
        'refuses a post notifyd accepts without delivering',
        Effect.fnUntraced(function* () {
            const { functions, notifications, canceled } = yield* mockNotifications;
            const posted = vi.spyOn(functions, 'notify_post').mockReturnValue(0);
            vi.spyOn(functions, 'notify_get_state').mockReturnValue(0);
            vi.spyOn(functions, 'notify_check').mockImplementation((_token, check) => {
                assertInstanceOf(check, Int32Array);
                check.set([posted.mock.calls.length === 0 ? 1 : 0]);
                return 0;
            });
            assert.include((yield* Effect.flip(notifications.post(FIRST.name))).reason, { _tag: 'PermissionDenied', method: 'post', pathOrDescriptor: FIRST.name });
            assert.deepStrictEqual(canceled.mock.calls, [[TOKEN]]);
        }),
    );

    suite.effect(
        'names each big-endian token across partial and joined reads',
        Effect.fnUntraced(function* () {
            const { notifications, emit, finish, canceled, registered } = yield* connectNotifications;
            const received = yield* Effect.scoped(
                Effect.gen(function* () {
                    const posted = yield* notifications.watch([FIRST.name, SECOND.name, FIRST.name]);
                    yield* emit('010203040506');
                    return yield* Stream.runCollect(posted.pipe(Stream.tap((name) => (name === FIRST.name ? Effect.andThen(emit('070805060708'), finish) : Effect.void))));
                }),
            );
            assert.deepStrictEqual(received, [FIRST.name, SECOND.name, SECOND.name]);
            assert.deepStrictEqual(
                registered.mock.calls.map(([name]) => name),
                [FIRST.name, SECOND.name],
            );
            assert.deepStrictEqual(canceled.mock.calls, [[SECOND.token], [FIRST.token]]);
        }),
    );

    suite.effect.each([
        { name: 'ending inside a token', frame: '010203', tag: 'UnexpectedEof' },
        { name: 'holding an unknown token', frame: '11223344', tag: 'InvalidData' },
    ] as const)(
        'fails a stream $name as $tag',
        Effect.fnUntraced(function* ({ frame, tag }) {
            const { notifications, emit, finish } = yield* connectNotifications;
            const posted = yield* notifications.watch([FIRST.name, SECOND.name]);
            yield* emit(frame);
            yield* finish;
            const failure = yield* posted.pipe(Stream.runCollect, Effect.flip);
            assert.include(failure.reason, { _tag: tag, method: 'watch', syscall: 'read' });
        }),
    );

    suite.effect(
        'frees the copied name when no dispatch source takes it',
        Effect.fnUntraced(function* () {
            const [{ functions }, notifications] = yield* Effect.all([Ffi, DarwinNotifications]);
            const copied = vi.spyOn(functions, 'strdup');
            const freed = vi.spyOn(functions, 'free');
            vi.spyOn(functions, 'dispatch_source_create').mockReturnValue(0n);
            const failure = yield* Effect.flip(notifications.relay(FIRST.name, { _tag: 'MemoryPressure', levels: ['DISPATCH_MEMORYPRESSURE_WARN'] }));
            assert.include(failure.reason, { _tag: 'BadArgument', method: 'relay' });
            assert.deepStrictEqual(copied.mock.calls, [[FIRST.name]]);
            assert.deepStrictEqual(freed.mock.calls, [[copied.mock.results[0]?.value]]);
        }),
    );

    suite.effect(
        'transfers the name to dispatch before activation and cancels the source before release',
        Effect.fnUntraced(function* (test) {
            const [{ ffi, functions, symbols }, notifications] = yield* Effect.all([Ffi, DarwinNotifications]);
            const { _dispatch_source_type_memorypressure } = symbols;
            const stack = yield* Ffi.scopedStack;
            const finalize = vi.fn<(name: bigint) => void>(functions.free);
            const context = stack.adopt(functions.strdup(FIRST.name), finalize);
            const copied = vi.spyOn(functions, 'strdup').mockReturnValue(context);
            const created = vi.spyOn(functions, 'dispatch_source_create').mockReturnValue(SOURCE);
            const installed = vi.spyOn(functions, 'dispatch_set_context').mockReturnValue(undefined);
            const finalizer = vi.spyOn(functions, 'dispatch_set_finalizer_f').mockReturnValue(undefined);
            const handler = vi.spyOn(functions, 'dispatch_source_set_event_handler_f').mockReturnValue(undefined);
            const activated = vi.spyOn(functions, 'dispatch_activate').mockReturnValue(undefined);
            const canceled = vi.spyOn(functions, 'dispatch_source_cancel').mockReturnValue(undefined);
            const released = vi.spyOn(functions, 'dispatch_release').mockReturnValue(undefined);
            yield* Effect.scoped(notifications.relay(FIRST.name, { _tag: 'MemoryPressure', levels: ['DISPATCH_MEMORYPRESSURE_WARN', 'DISPATCH_MEMORYPRESSURE_CRITICAL'] }));
            assert.deepStrictEqual(
                created.mock.calls.map((callArguments) => callArguments.slice(0, 3)),
                [[_dispatch_source_type_memorypressure(), 0n, 0x06n]],
            );
            assert.deepStrictEqual(copied.mock.calls, [[FIRST.name]]);
            assert.deepStrictEqual(installed.mock.calls, [[SOURCE, context]]);
            assert.deepStrictEqual(finalizer.mock.calls, [[SOURCE, functions.free.pointer]]);
            assert.deepStrictEqual(handler.mock.calls, [[SOURCE, functions.darwin_notify_relay.pointer]]);
            assert.deepStrictEqual([activated.mock.calls, canceled.mock.calls, released.mock.calls], [[[SOURCE]], [[SOURCE]], [[SOURCE]]]);

            test.expect(installed).toHaveBeenCalledBefore(activated);
            test.expect(finalizer).toHaveBeenCalledBefore(activated);
            test.expect(handler).toHaveBeenCalledBefore(activated);
            test.expect(activated).toHaveBeenCalledBefore(canceled);
            test.expect(canceled).toHaveBeenCalledBefore(released);

            assert.strictEqual(ffi.toString(context), FIRST.name);
            stack.dispose();
            assert.deepStrictEqual(finalize.mock.calls, [[context]]);

            test.expect(released).toHaveBeenCalledBefore(finalize);
        }),
    );
});
