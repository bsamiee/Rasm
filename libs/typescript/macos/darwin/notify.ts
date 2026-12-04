import { Buffer } from 'node:buffer';
import { Socket } from 'node:net';
import { Array, Context, Effect, Layer, Option, PlatformError, Record, Stream } from 'effect';
import { type Call, DarwinFfi, enumerator, scopedStack } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinNotification extends Context.Service<DarwinNotification>()('@rasm/darwin/notify/DarwinNotification', {
    make: Effect.gen(function* () {
        const { native, refused } = yield* DarwinFfi;
        const { NOTIFY_REUSE } = sdk.constants;
        const statuses = sdk.enumerations.notify_status;
        const tags = new Map<number, PlatformError.SystemErrorTag>([[statuses.NOTIFY_STATUS_NOT_AUTHORIZED, 'PermissionDenied']]);
        const call = (method: string, syscall: string, pathOrDescriptor: number | string): Call => ({ module: DarwinNotification.key, method, syscall, pathOrDescriptor });
        const refusal = (called: Call, status: number) =>
            PlatformError.systemError({
                _tag: tags.get(status) ?? 'Unknown',
                ...called,
                description: Option.match(
                    Record.findFirst(statuses, (value) => value === status),
                    { onNone: () => `notify status ${status}`, onSome: ([name]) => name },
                ),
            });
        const answered = (called: Call, invoke: () => number) => Effect.try({ try: invoke, catch: (cause) => PlatformError.badArgument({ module: called.module, method: called.method, cause }) }).pipe(Effect.flatMap((status) => (status === statuses.NOTIFY_STATUS_OK ? Effect.void : refusal(called, status))));
        const registered = (called: Call, register: (token: Int32Array) => number) =>
            Effect.acquireRelease(
                Effect.suspend(() => {
                    const token = new Int32Array(1);
                    return answered(called, () => register(token)).pipe(Effect.map(() => token[0] ?? -1));
                }),
                (token) => Effect.orDie(answered({ ...called, syscall: 'notify_cancel' }, () => native.notify_cancel(token))),
            );
        const readState = Effect.fnUntraced(function* (called: Call, token: number) {
            const state = new BigUint64Array(1);
            yield* answered(called, () => native.notify_get_state(token, state));
            return state[0] ?? 0n;
        });
        const readCheck = Effect.fnUntraced(function* (called: Call, token: number) {
            const check = new Int32Array(1);
            yield* answered(called, () => native.notify_check(token, check));
            return check[0] === 1;
        });
        const checked = (method: string, name: string) => registered(call(method, 'notify_register_check', name), (token) => native.notify_register_check(name, token));
        const listen = (descriptor: Int32Array) => (name: string, index: number) =>
            Effect.scoped(checked('notifications', name)).pipe(
                Effect.andThen(registered(call('notifications', 'notify_register_file_descriptor', name), (token) => native.notify_register_file_descriptor(name, descriptor, index === 0 ? 0 : NOTIFY_REUSE, token))),
                Effect.map((token) => [name, token] as const),
            );
        const post = (name: string) => answered(call('post', 'notify_post', name), () => native.notify_post(name));
        const register = Effect.fnUntraced(function* (name: string) {
            const token = yield* checked('register', name);
            return {
                state: readState(call('state', 'notify_get_state', name), token),
                setState: (value: bigint) =>
                    answered(call('setState', 'notify_set_state', name), () => native.notify_set_state(token, value)).pipe(
                        Effect.andThen(readState(call('setState', 'notify_get_state', name), token)),
                        Effect.flatMap((held) => (held === value ? Effect.void : refusal(call('setState', 'notify_set_state', name), statuses.NOTIFY_STATUS_NOT_AUTHORIZED))),
                    ),
                check: readCheck(call('check', 'notify_check', name), token),
            };
        });
        const notifications = Effect.fnUntraced(function* (names: Array.NonEmptyReadonlyArray<string>) {
            const descriptor = new Int32Array(1);
            const tokens = Record.fromEntries(yield* Effect.forEach(Array.dedupe(names), listen(descriptor)));
            const owned = yield* scopedStack;
            const [held = -1] = descriptor;
            const duplicate = native.dup(held);
            if (duplicate === -1) {
                return yield* refused(call('notifications', 'dup', held));
            }
            const socket = owned.adopt(new Socket({ fd: duplicate, readable: true, writable: false }), (open) => {
                open.destroy();
            });
            const read = call('notifications', 'read', duplicate);
            return Stream.fromAsyncIterable<Buffer, PlatformError.PlatformError>(socket, (cause) => PlatformError.systemError({ _tag: 'Unknown', ...read, cause })).pipe(
                Stream.flattenIterable,
                Stream.grouped(Int32Array.BYTES_PER_ELEMENT),
                Stream.mapEffect((bytes) => enumerator(tokens, Buffer.from(bytes).readInt32BE(), read)),
            );
        });
        return { post, register, notifications };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinNotification };
