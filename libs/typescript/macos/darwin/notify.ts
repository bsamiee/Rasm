import { Buffer } from 'node:buffer';
import { Socket } from 'node:net';
import { type Array, Context, Effect, Layer, Option, PlatformError, Predicate, Record, Stream } from 'effect';
import { type Call, DarwinFfi, scopedStack } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinNotification extends Context.Service<DarwinNotification>()('@rasm/darwin/notify/DarwinNotification', {
    make: Effect.gen(function* () {
        const { native, refused } = yield* DarwinFfi;
        const { NOTIFY_REUSE } = sdk.constants;
        const statuses = sdk.enumerations.notify_status;
        const tags = new Map<number, PlatformError.SystemErrorTag>([
            [statuses.NOTIFY_STATUS_NOT_AUTHORIZED, 'PermissionDenied'],
            [statuses.NOTIFY_STATUS_SERVER_NOT_FOUND, 'NotFound'],
        ]);
        const call = (method: string, syscall: string, pathOrDescriptor: number | string): Call => ({ module: DarwinNotification.key, method, syscall, pathOrDescriptor });
        const answered = (called: Call, status: number) =>
            status === statuses.NOTIFY_STATUS_OK
                ? Effect.void
                : PlatformError.systemError({
                      _tag: tags.get(status) ?? 'Unknown',
                      ...called,
                      description: Option.match(
                          Record.findFirst(statuses, (value) => value === status),
                          { onNone: () => `notify status ${status}`, onSome: ([name]) => name },
                      ),
                  });
        const cancel = (token: number) => {
            native.notify_cancel(token);
        };
        const post = (name: string) => Effect.suspend(() => answered(call('post', 'notify_post', name), native.notify_post(name)));
        const register = Effect.fnUntraced(function* (name: string) {
            const owned = yield* scopedStack;
            const registered = new Int32Array(1);
            yield* answered(call('register', 'notify_register_check', name), native.notify_register_check(name, registered));
            const token = owned.adopt(registered[0] ?? -1, cancel);
            return {
                state: Effect.suspend(() => {
                    const state = new BigUint64Array(1);
                    return answered(call('state', 'notify_get_state', name), native.notify_get_state(token, state)).pipe(Effect.as(state[0] ?? 0n));
                }),
                setState: (value: bigint) => Effect.suspend(() => answered(call('setState', 'notify_set_state', name), native.notify_set_state(token, value))),
                check: Effect.suspend(() => {
                    const check = new Int32Array(1);
                    return answered(call('check', 'notify_check', name), native.notify_check(token, check)).pipe(Effect.as(check[0] === 1));
                }),
            };
        });
        const notifications = Effect.fnUntraced(function* (names: Array.NonEmptyReadonlyArray<string>) {
            const owned = yield* scopedStack;
            const descriptor = new Int32Array(1);
            const tokens = yield* Effect.forEach(names, (name, index) => {
                const registered = new Int32Array(1);
                const status = native.notify_register_file_descriptor(name, descriptor, index === 0 ? 0 : NOTIFY_REUSE, registered);
                const [token = -1] = registered;
                if (status === statuses.NOTIFY_STATUS_OK) {
                    owned.adopt(token, cancel);
                }
                return answered(call('notifications', 'notify_register_file_descriptor', name), status).pipe(Effect.as([token, name] as const));
            });
            const [held = -1] = descriptor;
            const duplicate = native.dup(held);
            if (duplicate === -1) {
                return yield* refused(call('notifications', 'dup', held));
            }
            const socket = owned.adopt(new Socket({ fd: duplicate, readable: true, writable: false }), (open) => {
                open.destroy();
            });
            const named = new Map(tokens);
            return Stream.fromAsyncIterable<Buffer, PlatformError.PlatformError>(socket, (cause) => PlatformError.systemError({ _tag: 'Unknown', ...call('notifications', 'read', held), cause })).pipe(
                Stream.flattenIterable,
                Stream.grouped(Int32Array.BYTES_PER_ELEMENT),
                Stream.map((bytes) => named.get(Buffer.from(bytes).readInt32BE())),
                Stream.filter(Predicate.isNotUndefined),
            );
        });
        return { post, register, notifications };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinNotification };
