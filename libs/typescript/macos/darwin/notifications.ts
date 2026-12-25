import type { Buffer } from 'node:buffer';
import { closeSync } from 'node:fs';
import { Socket } from 'node:net';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { Array, Context, Effect, Layer, PlatformError, Predicate, Schema, Stream, Struct } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

const { dispatch_source_memorypressure_flags_t, dispatch_source_proc_flags_t, notify_status } = sdk.enumerations;

const Source = Schema.TaggedUnion({ MemoryPressure: { levels: Schema.Array(Schema.Literals(Struct.keys(dispatch_source_memorypressure_flags_t))) }, Process: { pid: Schema.Int, events: Schema.Array(Schema.Literals(Struct.keys(dispatch_source_proc_flags_t))) } });

class DarwinNotifications extends Context.Service<DarwinNotifications>()('@rasm/darwin/notifications/DarwinNotifications', {
    make: Effect.gen(function* () {
        const { functions, symbols, attempt, checkErrno, checkNotify } = yield* Ffi;
        const { _dispatch_source_type_memorypressure, _dispatch_source_type_proc } = symbols;
        const describe = Source.match({
            MemoryPressure: ({ levels }) => ({ type: _dispatch_source_type_memorypressure(), handle: 0n, mask: Ffi.encodeFlags(dispatch_source_memorypressure_flags_t, levels) }),
            Process: ({ pid, events }) => ({ type: _dispatch_source_type_proc(), handle: BigInt(pid), mask: Ffi.encodeFlags(dispatch_source_proc_flags_t, events) }),
        });
        const module: string = DarwinNotifications.key;
        const call = Ffi.describeCall(module);
        const notAuthorizedError = (method: string, syscall: { readonly name: string }, name: string) => Ffi.statusError(notify_status, notify_status.NOTIFY_STATUS_NOT_AUTHORIZED, call(method, syscall, name));
        const acquireToken = (called: ReturnType<typeof call>, run: (token: Int32Array) => number) =>
            Effect.acquireRelease(
                Effect.suspend(() => {
                    const token = new Int32Array(1);
                    return checkNotify(called, () => run(token)).pipe(Effect.map(() => token[0] ?? -1));
                }),
                (token) =>
                    Effect.sync(() => {
                        functions.notify_cancel(token);
                    }),
            );
        const register = Effect.fnUntraced(function* (method: string, name: string) {
            const token = yield* acquireToken(call(method, functions.notify_register_check, name), (slot) => functions.notify_register_check(name, slot));
            return {
                token,
                state: (caller: string) =>
                    Effect.suspend(() => {
                        const current = new BigUint64Array(1);
                        return checkNotify(call(caller, functions.notify_get_state, name), () => functions.notify_get_state(token, current)).pipe(Effect.map(() => current[0] ?? 0n));
                    }),
                check: (caller: string) =>
                    Effect.suspend(() => {
                        const changed = new Int32Array(1);
                        return checkNotify(call(caller, functions.notify_check, name), () => functions.notify_check(token, changed)).pipe(Effect.map(() => changed[0] !== 0));
                    }),
            };
        });
        return {
            post: Effect.fnUntraced(function* (name: string) {
                const { state, check } = yield* register('post', name);
                yield* check('post');
                yield* checkNotify(call('post', functions.notify_post, name), () => functions.notify_post(name));
                yield* state('post');
                yield* check('post').pipe(Effect.filterOrFail(Boolean, () => notAuthorizedError('post', functions.notify_post, name)));
            }, Effect.scoped),
            register: Effect.fnUntraced(function* (name: string) {
                const { token, state, check } = yield* register('register', name);
                return {
                    state: state('state'),
                    setState: Effect.fnUntraced(function* (value: bigint) {
                        yield* checkNotify(call('setState', functions.notify_set_state, name), () => functions.notify_set_state(token, value));
                        yield* (yield* state('setState')) === value ? Effect.void : Effect.fail(notAuthorizedError('setState', functions.notify_set_state, name));
                    }),
                    check: check('check'),
                };
            }),
            relay: (name: string, relayed: typeof Source.Type) =>
                Effect.acquireRelease(
                    Effect.gen(function* () {
                        const { type, handle, mask } = describe(relayed);
                        const context = yield* checkErrno(
                            call('relay', functions.strdup, name),
                            () => functions.strdup(name),
                            (copied) => copied === 0n,
                        );
                        const source = yield* attempt(call('relay', functions.dispatch_source_create, name), () => functions.dispatch_source_create(type, handle, BigInt(mask), functions.dispatch_get_global_queue(BigInt(sdk.constants.DISPATCH_QUEUE_PRIORITY_DEFAULT), 0n))).pipe(
                            Effect.filterOrFail(Predicate.isTruthy, () => PlatformError.badArgument({ module, method: 'relay', description: `no ${relayed._tag} source has handle ${handle} and events ${mask}` })),
                            Effect.tapError(() =>
                                Effect.sync(() => {
                                    functions.free(context);
                                }),
                            ),
                        );
                        functions.dispatch_set_context(source, context);
                        functions.dispatch_set_finalizer_f(source, functions.free.pointer);
                        functions.dispatch_source_set_event_handler_f(source, functions.notify_post.pointer);
                        functions.dispatch_activate(source);
                        return source;
                    }),
                    (source) =>
                        Effect.sync(() => {
                            functions.dispatch_source_cancel(source);
                            functions.dispatch_release(source);
                        }),
                ).pipe(Effect.asVoid),
            watch: Effect.fnUntraced(function* (names: Array.NonEmptyReadonlyArray<string>) {
                const unique = Array.dedupe(names);
                yield* Effect.forEach(unique, (name) => Effect.scoped(register('watch', name)));
                const descriptorSlot = Int32Array.of(-1);
                const tokens = yield* Effect.forEach(unique, (name, index) => acquireToken(call('watch', functions.notify_register_file_descriptor, name), (slot) => functions.notify_register_file_descriptor(name, descriptorSlot, index === 0 ? 0 : sdk.constants.NOTIFY_REUSE, slot)));
                const byToken: ReadonlyMap<number, string> = new Map(Array.zip(tokens, unique));
                const [descriptor = -1] = descriptorSlot;
                const { fd, socket } = yield* Effect.acquireRelease(
                    checkErrno(
                        call('watch', functions.dup, descriptor),
                        () => functions.dup(descriptor),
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
                return fromReadable<Buffer, PlatformError.PlatformError>({ evaluate: () => socket, onError: (cause) => PlatformError.systemError({ _tag: 'Unknown', ...read, cause }), readSize: Int32Array.BYTES_PER_ELEMENT, closeOnDone: false }).pipe(
                    Stream.mapEffect((frame) =>
                        frame.length === Int32Array.BYTES_PER_ELEMENT
                            ? Effect.fromNullishOr(byToken.get(frame.readInt32BE())).pipe(Effect.mapError(() => Ffi.invalidError(read, `token ${frame.readInt32BE()} matches no watched notification`)))
                            : Effect.fail(PlatformError.systemError({ _tag: 'UnexpectedEof', ...read, description: `notification stream ended after ${frame.length} of ${Int32Array.BYTES_PER_ELEMENT} bytes` })),
                    ),
                );
            }),
        };
    }),
}) {
    static readonly Source = Source;
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Ffi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinNotifications };
