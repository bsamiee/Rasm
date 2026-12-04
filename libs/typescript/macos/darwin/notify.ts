import { Buffer } from 'node:buffer';
import { Socket } from 'node:net';
import { Array, Context, Effect, Layer, PlatformError, Record, Stream } from 'effect';
import { type Call, DarwinFfi, enumerator, scopedStack } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinNotification extends Context.Service<DarwinNotification>()('@rasm/darwin/notify/DarwinNotification', {
    make: Effect.gen(function* () {
        const { native, refused } = yield* DarwinFfi;
        const { NOTIFY_REUSE } = sdk.constants;
        const statuses = sdk.enumerations.notify_status;
        const call = (method: string, syscall: string, pathOrDescriptor: number | string): Call => ({ module: DarwinNotification.key, method, syscall, pathOrDescriptor });
        const refusal = (called: Call, status: number) => enumerator(statuses, status, called).pipe(Effect.flatMap((description) => PlatformError.systemError({ _tag: status === statuses.NOTIFY_STATUS_NOT_AUTHORIZED ? 'PermissionDenied' : 'Unknown', ...called, description })));
        const answered = <A extends readonly unknown[]>(method: string, name: string, invoke: (...args: A) => number, ...args: A) =>
            Effect.try({ try: () => invoke(...args), catch: (cause): PlatformError.PlatformError => PlatformError.badArgument({ module: DarwinNotification.key, method, cause }) }).pipe(Effect.flatMap((status) => (status === statuses.NOTIFY_STATUS_OK ? Effect.void : refusal(call(method, invoke.name, name), status))));
        const registered = <A extends readonly unknown[]>(method: string, name: string, invoke: (...args: [...A, Int32Array]) => number, ...args: A) =>
            Effect.acquireRelease(
                Effect.gen(function* () {
                    const token = new Int32Array(1);
                    yield* answered(method, name, invoke, ...args, token);
                    return token[0] ?? -1;
                }),
                (token) => Effect.orDie(answered(method, name, native.notify_cancel, token)),
            );
        const post = (name: string) => answered('post', name, native.notify_post, name);
        const register = Effect.fnUntraced(function* (name: string) {
            const token = yield* registered('register', name, native.notify_register_check, name);
            const state = Effect.gen(function* () {
                const current = new BigUint64Array(1);
                yield* answered('state', name, native.notify_get_state, token, current);
                return current[0] ?? 0n;
            });
            return {
                state,
                setState: (value: bigint) =>
                    answered('setState', name, native.notify_set_state, token, value).pipe(
                        Effect.andThen(state),
                        Effect.flatMap((held) => (held === value ? Effect.void : refusal(call('setState', native.notify_set_state.name, name), statuses.NOTIFY_STATUS_NOT_AUTHORIZED))),
                    ),
                check: Effect.gen(function* () {
                    const changed = new Int32Array(1);
                    yield* answered('check', name, native.notify_check, token, changed);
                    return changed[0] === 1;
                }),
            };
        });
        const notifications = Effect.fnUntraced(function* (names: Array.NonEmptyReadonlyArray<string>) {
            const unique = Array.dedupe(names);
            const descriptor = new Int32Array(1);
            const tokens = yield* Effect.forEach(unique, (name, index) => Effect.scoped(registered('notifications', name, native.notify_register_check, name)).pipe(Effect.andThen(registered('notifications', name, native.notify_register_file_descriptor, name, descriptor, index === 0 ? 0 : NOTIFY_REUSE))));
            const named = Record.fromEntries(Array.zip(unique, tokens));
            const owned = yield* scopedStack;
            const [held = -1] = descriptor;
            const duplicate = native.dup(held);
            const socket =
                duplicate === -1
                    ? yield* refused(call('notifications', native.dup.name, held))
                    : owned.adopt(new Socket({ fd: duplicate, readable: true, writable: false }), (open) => {
                          open.destroy();
                      });
            const read = call('notifications', 'read', duplicate);
            return Stream.fromAsyncIterable<Buffer, PlatformError.PlatformError>(socket, (cause) => PlatformError.systemError({ _tag: 'Unknown', ...read, cause })).pipe(
                Stream.flattenIterable,
                Stream.grouped(Int32Array.BYTES_PER_ELEMENT),
                Stream.mapEffect((bytes) => enumerator(named, Buffer.from(bytes).readInt32BE(), read)),
            );
        });
        return { post, register, notifications };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinNotification };
