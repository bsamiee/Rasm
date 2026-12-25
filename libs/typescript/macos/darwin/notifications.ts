import { Buffer } from 'node:buffer';
import { closeSync } from 'node:fs';
import { Socket } from 'node:net';
import { Array, Context, Effect, Layer, PlatformError, Result, Stream } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

class Notifications extends Context.Service<Notifications>()('@rasm/darwin/notifications', {
    make: Effect.gen(function* () {
        const { functions, checkErrno } = yield* Ffi;
        const { NOTIFY_STATUS_OK, NOTIFY_STATUS_NOT_AUTHORIZED } = sdk.enumerations.notify_status;
        const call = (method: string, syscall: { readonly name: string }, name: string | number): Parameters<Ffi['Service']['failPosix']>[0] => ({ module: Notifications.key, method, syscall: syscall.name, pathOrDescriptor: name });
        const invoke = (called: Parameters<Ffi['Service']['failPosix']>[0], run: () => number) =>
            Effect.try({ try: run, catch: (cause): PlatformError.PlatformError => PlatformError.badArgument({ module: Notifications.key, method: called.method, cause }) }).pipe(
                Effect.filterOrFail(
                    (status) => status === NOTIFY_STATUS_OK,
                    (status) => Ffi.failStatus(sdk.enumerations.notify_status, status, called),
                ),
            );
        const acquireToken = (called: Parameters<Ffi['Service']['failPosix']>[0], run: (token: Int32Array) => number) =>
            Effect.acquireRelease(
                Effect.suspend(() => {
                    const token = new Int32Array(1);
                    return invoke(called, () => run(token)).pipe(Effect.map(() => token[0] ?? -1));
                }),
                (token) =>
                    Effect.sync(() => {
                        functions.notify_cancel(token);
                    }),
            );
        const readState = (method: string, name: string, token: number) =>
            Effect.suspend(() => {
                const current = new BigUint64Array(1);
                return invoke(call(method, functions.notify_get_state, name), () => functions.notify_get_state(token, current)).pipe(Effect.map(() => current[0] ?? 0n));
            });
        const readCheck = (method: string, name: string, token: number) =>
            Effect.suspend(() => {
                const changed = new Int32Array(1);
                return invoke(call(method, functions.notify_check, name), () => functions.notify_check(token, changed)).pipe(Effect.map(() => changed[0] !== 0));
            });
        return {
            post: Effect.fnUntraced(function* (name: string) {
                const token = yield* acquireToken(call('post', functions.notify_register_check, name), (held) => functions.notify_register_check(name, held));
                yield* readCheck('post', name, token);
                yield* invoke(call('post', functions.notify_post, name), () => functions.notify_post(name));
                yield* readState('post', name, token);
                yield* readCheck('post', name, token).pipe(Effect.filterOrFail(Boolean, () => Ffi.failStatus(sdk.enumerations.notify_status, NOTIFY_STATUS_NOT_AUTHORIZED, call('post', functions.notify_post, name))));
            }, Effect.scoped),
            register: Effect.fnUntraced(function* (name: string) {
                const token = yield* acquireToken(call('register', functions.notify_register_check, name), (held) => functions.notify_register_check(name, held));
                return {
                    state: readState('state', name, token),
                    setState: (value: bigint) =>
                        invoke(call('setState', functions.notify_set_state, name), () => functions.notify_set_state(token, value)).pipe(
                            Effect.andThen(readState('setState', name, token)),
                            Effect.filterOrFail(
                                (held) => held === value,
                                () => Ffi.failStatus(sdk.enumerations.notify_status, NOTIFY_STATUS_NOT_AUTHORIZED, call('setState', functions.notify_set_state, name)),
                            ),
                            Effect.asVoid,
                        ),
                    check: readCheck('check', name, token),
                };
            }),
            relay: (name: string, { type, handle, mask }: { readonly type: bigint; readonly handle: bigint; readonly mask: bigint }) =>
                Effect.acquireRelease(
                    checkErrno(
                        call('relay', functions.strdup, name),
                        () => functions.strdup(name),
                        (context) => context === 0n,
                    ).pipe(
                        Effect.map((context) => {
                            const source = functions.dispatch_source_create(type, handle, mask, functions.dispatch_get_global_queue(BigInt(sdk.constants.DISPATCH_QUEUE_PRIORITY_DEFAULT), 0n));
                            functions.dispatch_set_context(source, context);
                            functions.dispatch_set_finalizer_f(source, functions.free.pointer);
                            functions.dispatch_source_set_event_handler_f(source, functions.notify_post.pointer);
                            functions.dispatch_activate(source);
                            return source;
                        }),
                    ),
                    (source) =>
                        Effect.sync(() => {
                            functions.dispatch_source_cancel(source);
                            functions.dispatch_release(source);
                        }),
                ).pipe(Effect.asVoid),
            watch: Effect.fnUntraced(function* (names: Array.NonEmptyReadonlyArray<string>) {
                const unique = Array.dedupe(names);
                yield* Effect.forEach(unique, (name) => Effect.scoped(acquireToken(call('watch', functions.notify_register_check, name), (held) => functions.notify_register_check(name, held))));
                const descriptor = Int32Array.of(-1);
                const tokens = yield* Effect.forEach(unique, (name, index) => acquireToken(call('watch', functions.notify_register_file_descriptor, name), (held) => functions.notify_register_file_descriptor(name, descriptor, index === 0 ? 0 : sdk.constants.NOTIFY_REUSE, held)));
                const byToken: ReadonlyMap<number, string> = new Map(Array.zip(tokens, unique));
                const [held = -1] = descriptor;
                const { fd, socket } = yield* Effect.acquireRelease(
                    checkErrno(
                        call('watch', functions.dup, held),
                        () => functions.dup(held),
                        (duplicate) => duplicate === -1,
                    ).pipe(
                        Effect.flatMap((duplicate) =>
                            Effect.try({ try: () => ({ fd: duplicate, socket: new Socket({ fd: duplicate, readable: true, writable: false }) }), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', ...call('watch', Socket, duplicate), cause }) }).pipe(
                                Effect.tapError(() =>
                                    Effect.sync(() => {
                                        closeSync(duplicate);
                                    }),
                                ),
                            ),
                        ),
                    ),
                    (opened) =>
                        Effect.sync(() => {
                            opened.socket.destroy();
                        }),
                );
                const read = call('watch', { name: 'read' }, fd);
                return Stream.fromAsyncIterable<Buffer, PlatformError.PlatformError>({ [Symbol.asyncIterator]: () => socket.iterator({ destroyOnReturn: false }) }, (cause) => PlatformError.systemError({ _tag: 'Unknown', ...read, cause })).pipe(
                    Stream.mapAccum(
                        (): Buffer => Buffer.alloc(0),
                        (carry, chunk) => {
                            const joined = Buffer.concat([carry, chunk]);
                            const whole = joined.length - (joined.length % Int32Array.BYTES_PER_ELEMENT);
                            return [
                                joined.subarray(whole),
                                Array.allocate(whole / Int32Array.BYTES_PER_ELEMENT)
                                    .keys()
                                    .map((index) => Result.succeed(joined.readInt32BE(index * Int32Array.BYTES_PER_ELEMENT)))
                                    .toArray(),
                            ] as const;
                        },
                        { onHalt: (carry): readonly Result.Result<number, PlatformError.PlatformError>[] => (carry.length === 0 ? [] : [Result.fail(PlatformError.systemError({ _tag: 'UnexpectedEof', ...read, description: `notification stream ended after ${carry.length} of ${Int32Array.BYTES_PER_ELEMENT} bytes` }))]) },
                    ),
                    Stream.mapEffect((token) => Effect.fromResult(token).pipe(Effect.flatMap((posted) => Effect.fromNullishOr(byToken.get(posted)).pipe(Effect.mapError(() => PlatformError.systemError({ _tag: 'InvalidData', ...read, description: `token ${posted} matches no watched notification` })))))),
                );
            }),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Ffi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Notifications };
