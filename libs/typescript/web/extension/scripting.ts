import { type Cause, Effect, Predicate, Queue, Result, Schema, SchemaAST, Stream, UndefinedOr } from 'effect';
import { ExtensionError } from '#/errors';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Scripting = {
    inject: Effect.fn('Scripting.inject')(function* <Args extends unknown[] = [], R = unknown>(
        target: chrome.scripting.InjectionTarget,
        entry: { readonly world?: `${chrome.scripting.ExecutionWorld}`; readonly injectImmediately?: boolean } & (
            | { readonly kind: 'script'; readonly file: string }
            | { readonly kind: 'injection'; readonly func: () => R; readonly args?: never }
            | { readonly kind: 'injection'; readonly func: (...args: Args) => R; readonly args: [...NoInfer<Args>] | ((zoom: number) => [...NoInfer<Args>]) }
        ),
    ) {
        const zoom = ExtensionError.call('tab zoom', () => browser.tabs.getZoom(target.tabId));
        const base = { target, injectImmediately: entry.injectImmediately ?? true, ...UndefinedOr.map(entry.world, (world) => ({ world })) };
        const execute = (injection: chrome.scripting.ScriptInjection<Args, R>): Effect.Effect<readonly { readonly documentId: string; readonly frameId: number; readonly result?: Awaited<R> }[], ExtensionError> => ExtensionError.call('execute script', () => browser.scripting.executeScript(injection));
        if (entry.kind === 'script') {
            return yield* Effect.all({ zoom, results: execute({ ...base, files: [entry.file] }) }, { concurrency: 'unbounded' });
        }
        if (Predicate.isFunction(entry.args)) {
            const factor = yield* zoom;
            return { zoom: factor, results: yield* execute({ ...base, func: entry.func, args: entry.args(factor) }) };
        }
        return yield* Effect.all({ zoom, results: execute(entry.args === undefined ? { ...base, func: entry.func } : { ...base, func: entry.func, args: entry.args }) }, { concurrency: 'unbounded' });
    }),
    port: Effect.fn('Scripting.port')(function* <
        P extends {
            readonly name: string;
            readonly onMessage: {
                readonly addListener: (callback: (message: unknown) => void) => void;
                readonly removeListener: (callback: (message: unknown) => void) => void;
            };
            readonly onDisconnect: {
                readonly addListener: (callback: () => void) => void;
                readonly removeListener: (callback: () => void) => void;
            };
            readonly postMessage: (message: unknown) => void;
            readonly disconnect: () => void;
        },
        Incoming extends Schema.Top,
        Outgoing extends Schema.Top = Incoming,
    >(
        port: P,
        incoming: Incoming,
        {
            outgoing,
            capacity = 64,
            onDecodeError,
            validateOutgoing = false,
        }: {
            readonly outgoing?: Outgoing;
            readonly capacity?: number;
            readonly onDecodeError?: (message: unknown, cause: Schema.SchemaError) => void;
            readonly validateOutgoing?: boolean;
        } = {},
    ) {
        const queue = yield* Queue.bounded<unknown, Cause.Done>(capacity);
        const onMessage = (message: unknown): void => {
            Queue.offerUnsafe(queue, message);
        };
        const onDisconnect = (): void => {
            Queue.endUnsafe(queue);
        };
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                port.onMessage.addListener(onMessage);
                port.onDisconnect.addListener(onDisconnect);
            }),
            () =>
                Effect.sync(() => {
                    port.onMessage.removeListener(onMessage);
                    port.onDisconnect.removeListener(onDisconnect);
                    Queue.endUnsafe(queue);
                    port.disconnect();
                }),
        );
        const decode = Schema.decodeUnknownEffect(incoming);
        const encode = outgoing !== undefined && (validateOutgoing || SchemaAST.toType(outgoing.ast) !== outgoing.ast) ? Schema.encodeEffect(outgoing) : undefined;
        const post = (payload: unknown): Effect.Effect<void, ExtensionError> => Effect.try({ try: () => port.postMessage(payload), catch: ExtensionError.from({ _tag: 'Unavailable' }, port.name) }).pipe(Effect.asVoid);
        return {
            port,
            messages: Stream.filterMapEffect(Stream.fromQueue(queue), (message) =>
                decode(message).pipe(
                    Effect.map(Result.succeed),
                    Effect.catch((error) =>
                        UndefinedOr.match(onDecodeError, {
                            onUndefined: () => Effect.logWarning('Dropped malformed port message').pipe(Effect.annotateLogs({ port: port.name, error })),
                            onDefined: (report) => Effect.sync(() => report(message, error)),
                        }).pipe(Effect.as(Result.failVoid)),
                    ),
                ),
            ),
            send: encode === undefined ? (message: Outgoing['Type']) => post(message) : (message: Outgoing['Type']) => Effect.flatMap(encode(message), post),
        };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scripting };
