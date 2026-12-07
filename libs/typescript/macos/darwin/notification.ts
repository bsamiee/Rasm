import { Buffer } from 'node:buffer';
import { closeSync } from 'node:fs';
import { Socket } from 'node:net';
import { Array, Context, Effect, Layer, PlatformError, Result, Stream } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinNotification extends Context.Service<DarwinNotification>()('@rasm/darwin/notification/DarwinNotification', {
    make: Effect.gen(function* () {
        const { functions, checkErrno } = yield* Ffi;
        const { NOTIFY_STATUS_OK, NOTIFY_STATUS_NOT_AUTHORIZED } = sdk.enumerations.notify_status;
        const call = (method: string, syscall: { readonly name: string }, name: string | number): Parameters<typeof Ffi.failStatus>[2] => ({ module: DarwinNotification.key, method, syscall: syscall.name, pathOrDescriptor: name });
        const invoke = (called: ReturnType<typeof call>, run: () => number) =>
            Effect.try({ try: run, catch: (cause): PlatformError.PlatformError => PlatformError.badArgument({ module: DarwinNotification.key, method: called.method, cause }) }).pipe(
                Effect.filterOrFail(
                    (status) => status === NOTIFY_STATUS_OK,
                    (status) => Ffi.failStatus(sdk.enumerations.notify_status, status, called),
                ),
            );
        const acquireToken = (called: ReturnType<typeof call>, run: (token: Int32Array) => number) =>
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
        const readState = (called: ReturnType<typeof call>, token: number) =>
            Effect.suspend(() => {
                const current = new BigUint64Array(1);
                return invoke(called, () => functions.notify_get_state(token, current)).pipe(Effect.map(() => current[0] ?? 0n));
            });
        const readCheck = (called: ReturnType<typeof call>, token: number) =>
            Effect.suspend(() => {
                const changed = new Int32Array(1);
                return invoke(called, () => functions.notify_check(token, changed)).pipe(Effect.map(() => changed[0] !== 0));
            });
        return {
            post: Effect.fnUntraced(function* (name: string) {
                const token = yield* acquireToken(call('post', functions.notify_register_check, name), (held) => functions.notify_register_check(name, held));
                yield* readCheck(call('post', functions.notify_check, name), token);
                yield* invoke(call('post', functions.notify_post, name), () => functions.notify_post(name));
                yield* readState(call('post', functions.notify_get_state, name), token);
                yield* readCheck(call('post', functions.notify_check, name), token).pipe(Effect.filterOrFail(Boolean, () => Ffi.failStatus(sdk.enumerations.notify_status, NOTIFY_STATUS_NOT_AUTHORIZED, call('post', functions.notify_post, name))));
            }, Effect.scoped),
            register: Effect.fnUntraced(function* (name: string) {
                const token = yield* acquireToken(call('register', functions.notify_register_check, name), (held) => functions.notify_register_check(name, held));
                return {
                    state: readState(call('state', functions.notify_get_state, name), token),
                    setState: (value: bigint) =>
                        invoke(call('setState', functions.notify_set_state, name), () => functions.notify_set_state(token, value)).pipe(
                            Effect.andThen(readState(call('setState', functions.notify_get_state, name), token)),
                            Effect.filterOrFail(
                                (held) => held === value,
                                () => Ffi.failStatus(sdk.enumerations.notify_status, NOTIFY_STATUS_NOT_AUTHORIZED, call('setState', functions.notify_set_state, name)),
                            ),
                            Effect.asVoid,
                        ),
                    check: readCheck(call('check', functions.notify_check, name), token),
                };
            }),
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
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Ffi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinNotification };
