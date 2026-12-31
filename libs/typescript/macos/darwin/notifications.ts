import { Array, Context, Effect, Layer, PlatformError, Predicate, Schema, Stream, Struct } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { dispatch_source_memorypressure_flags_t, dispatch_source_proc_flags_t, notify_status } = sdk.enumerations;

// --- [TYPES] ---------------------------------------------------------------------------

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
        const readSlot = Effect.fnUntraced(function* <A extends Int32Array | BigUint64Array>(called: ReturnType<typeof call>, Storage: new (length: number) => A, run: (slot: A) => number) {
            const slot = new Storage(1);
            yield* checkNotify(called, () => run(slot));
            return slot;
        });
        const acquireToken = (called: ReturnType<typeof call>, run: (token: Int32Array) => number) =>
            Effect.acquireRelease(
                Effect.map(readSlot(called, Int32Array, run), ([token = -1]) => token),
                (token) => Effect.sync(() => functions.notify_cancel(token)),
            );
        const register = Effect.fnUntraced(function* (method: string, name: string) {
            const token = yield* acquireToken(call(method, functions.notify_register_check, name), (slot) => functions.notify_register_check(name, slot));
            return {
                token,
                state: (caller: string) =>
                    Effect.map(
                        readSlot(call(caller, functions.notify_get_state, name), BigUint64Array, (slot) => functions.notify_get_state(token, slot)),
                        ([value = 0n]) => value,
                    ),
                check: (caller: string) =>
                    Effect.map(
                        readSlot(call(caller, functions.notify_check, name), Int32Array, (slot) => functions.notify_check(token, slot)),
                        ([changed]) => changed !== 0,
                    ),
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
                        const handler = functions.darwin_notify_relay.pointer;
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
                        functions.dispatch_source_set_event_handler_f(source, handler);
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
                const descriptorSlot = Int32Array.of(-1);
                const tokens = yield* Effect.forEach(unique, (name, index) => acquireToken(call('watch', functions.notify_register_file_descriptor, name), (slot) => functions.notify_register_file_descriptor(name, descriptorSlot, index === 0 ? 0 : sdk.constants.NOTIFY_REUSE, slot)));
                const byToken: ReadonlyMap<number, string> = new Map(Array.zip(tokens, unique));
                const [descriptor = -1] = descriptorSlot;
                const called = call('watch', functions.dup, descriptor);
                const { bytes, read } = yield* Ffi.readDescriptor(called, checkErrno(called, () => functions.dup(descriptor)).pipe(Effect.bindTo('fd')), Int32Array.BYTES_PER_ELEMENT);
                return bytes.pipe(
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
