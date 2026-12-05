import { Buffer } from 'node:buffer';
import { closeSync } from 'node:fs';
import { Socket } from 'node:net';
import { Array, Cause, Context, Effect, Function, Layer, Option, PlatformError, Queue, Stream } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Parameters<Ffi['Service']['failPosix']>[0];

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinNotification extends Context.Service<DarwinNotification>()('@rasm/darwin/notification/DarwinNotification', {
    make: Effect.gen(function* () {
        const { native, failPosix } = yield* Ffi;
        const { NOTIFY_REUSE } = sdk.constants;
        const statuses = sdk.enumerations.notify_status;
        const call = (method: string, syscall: string, pathOrDescriptor: number | string): Call => ({ module: DarwinNotification.key, method, syscall, pathOrDescriptor });
        const failStatus = (called: Call, status: number) => Ffi.decodeEnum(statuses, status, called).pipe(Effect.flatMap((description) => PlatformError.systemError({ _tag: status === statuses.NOTIFY_STATUS_NOT_AUTHORIZED ? 'PermissionDenied' : 'Unknown', ...called, description })));
        const invoke = <A extends readonly unknown[]>(method: string, name: string, fn: (...args: A) => number, ...args: A) =>
            Effect.try({ try: () => fn(...args), catch: (cause): PlatformError.PlatformError => PlatformError.badArgument({ module: DarwinNotification.key, method, cause }) }).pipe(Effect.flatMap((status) => (status === statuses.NOTIFY_STATUS_OK ? Effect.void : failStatus(call(method, fn.name, name), status))));
        const acquireToken = <A extends readonly unknown[]>(method: string, name: string, fn: (...args: [...A, Int32Array]) => number, ...args: A) =>
            Effect.acquireRelease(
                Effect.gen(function* () {
                    const token = new Int32Array(1);
                    yield* invoke(method, name, fn, ...args, token);
                    return token[0] ?? -1;
                }),
                (token) =>
                    Effect.sync(() => {
                        native.notify_cancel(token);
                    }),
            );
        const duplicateSocket = (fd: number) =>
            Effect.acquireRelease(
                Effect.suspend(() => {
                    const duplicate = native.dup(fd);
                    return duplicate === -1 ? failPosix(call('watch', native.dup.name, fd)) : openReadSocket(duplicate, call('watch', 'Socket', duplicate));
                }),
                destroySocket,
            );
        const readState = Effect.fnUntraced(function* (method: string, name: string, token: number) {
            const current = new BigUint64Array(1);
            yield* invoke(method, name, native.notify_get_state, token, current);
            return current[0] ?? 0n;
        });
        const readCheck = Effect.fnUntraced(function* (method: string, name: string, token: number) {
            const changed = new Int32Array(1);
            yield* invoke(method, name, native.notify_check, token, changed);
            return changed[0] === 1;
        });
        const post = Effect.fnUntraced(function* (name: string) {
            const token = yield* acquireToken('post', name, native.notify_register_check, name);
            yield* readCheck('post', name, token);
            yield* invoke('post', name, native.notify_post, name);
            yield* readState('post', name, token);
            const counted = yield* readCheck('post', name, token);
            return yield* counted ? Effect.void : failStatus(call('post', native.notify_post.name, name), statuses.NOTIFY_STATUS_NOT_AUTHORIZED);
        }, Effect.scoped);
        const register = Effect.fnUntraced(function* (name: string) {
            const token = yield* acquireToken('register', name, native.notify_register_check, name);
            return {
                state: readState('state', name, token),
                setState: Effect.fnUntraced(function* (value: bigint) {
                    yield* invoke('setState', name, native.notify_set_state, token, value);
                    const held = yield* readState('setState', name, token);
                    return yield* held === value ? Effect.void : failStatus(call('setState', native.notify_set_state.name, name), statuses.NOTIFY_STATUS_NOT_AUTHORIZED);
                }),
                check: readCheck('check', name, token),
            };
        });
        const watch = Effect.fnUntraced(function* (names: Array.NonEmptyReadonlyArray<string>) {
            const unique = Array.dedupe(names);
            yield* Effect.forEach(unique, (name) => Effect.scoped(acquireToken('watch', name, native.notify_register_check, name)));
            const descriptor = Int32Array.of(-1);
            const tokens = yield* Effect.forEach(unique, (name, index) => acquireToken('watch', name, native.notify_register_file_descriptor, name, descriptor, index === 0 ? 0 : NOTIFY_REUSE));
            const byToken: ReadonlyMap<number, string> = new Map(Array.zip(tokens, unique));
            const [held = -1] = descriptor;
            const { fd, socket } = yield* duplicateSocket(held);
            const read = call('watch', 'read', fd);
            return streamTokens(socket, read).pipe(
                Stream.mapEffect((token) =>
                    Option.match(Option.fromUndefinedOr(byToken.get(token)), {
                        onNone: () => PlatformError.systemError({ _tag: 'InvalidData', ...read, description: `token ${token} matches no watched notification` }),
                        onSome: Effect.succeed,
                    }),
                ),
            );
        });
        return { post, register, watch };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Ffi.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const openReadSocket = (fd: number, called: Call) =>
    Effect.try({
        try: () => {
            try {
                return { fd, socket: new Socket({ fd, readable: true, writable: false }) };
            } catch (error) {
                closeSync(fd);
                throw error;
            }
        },
        catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', ...called, cause }),
    });
const destroySocket = ({ socket }: { readonly socket: Socket }) =>
    Effect.sync(() => {
        socket.destroy();
    });
const streamTokens = (socket: Socket, read: Call) =>
    Stream.callback<number, PlatformError.PlatformError>((queue) => {
        if (socket.destroyed || socket.readableEnded) {
            Queue.endUnsafe(queue);
            return Effect.void;
        }
        const partial = Buffer.allocUnsafe(Int32Array.BYTES_PER_ELEMENT);
        let held = 0;
        const onData = (chunk: Buffer) => {
            let offset = 0;
            if (held > 0) {
                const take = Math.min(Int32Array.BYTES_PER_ELEMENT - held, chunk.length);
                chunk.copy(partial, held, 0, take);
                held += take;
                offset += take;
                if (held === Int32Array.BYTES_PER_ELEMENT) {
                    Queue.offerUnsafe(queue, partial.readInt32BE(0));
                    held = 0;
                }
            }
            while (offset + Int32Array.BYTES_PER_ELEMENT <= chunk.length) {
                Queue.offerUnsafe(queue, chunk.readInt32BE(offset));
                offset += Int32Array.BYTES_PER_ELEMENT;
            }
            if (offset < chunk.length) {
                held = chunk.copy(partial, 0, offset);
            }
        };
        const onError = (cause: Error) => {
            held = 0;
            Queue.failCauseUnsafe(queue, Cause.fail(PlatformError.systemError({ _tag: 'Unknown', ...read, cause })));
        };
        const onEnd = () => {
            if (held > 0) {
                Queue.failCauseUnsafe(queue, Cause.fail(PlatformError.systemError({ _tag: 'UnexpectedEof', ...read, description: `notification stream ended after ${held} of ${Int32Array.BYTES_PER_ELEMENT} bytes` })));
            } else {
                Queue.endUnsafe(queue);
            }
        };
        socket.on('data', onData);
        socket.on('error', onError);
        socket.on('end', onEnd);
        socket.on('close', onEnd);
        return Effect.sync(() => {
            socket.off('data', onData);
            socket.off('error', onError);
            socket.off('end', onEnd);
            socket.off('close', onEnd);
            socket.pause();
        }).pipe(Function.constant, Effect.addFinalizer);
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinNotification };
