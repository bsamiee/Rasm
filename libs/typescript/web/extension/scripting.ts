import { type Cause, Effect, Function, Predicate, Queue, Schema, Stream, UndefinedOr } from 'effect';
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
    forwardZoom: ({ tabId, send }: { readonly tabId?: number; readonly send?: (zoom: number, tabId: number) => void } = {}): (() => void) => {
        const listener = (info: chrome.tabs.OnZoomChangeInfo): void => {
            if (tabId === undefined || info.tabId === tabId) {
                (send ?? ((pageZoom: number, target: number) => browser.tabs.sendMessage(target, { pageZoom }).catch(Function.constVoid)))(info.newZoomFactor, info.tabId);
            }
        };
        browser.tabs.onZoomChange.addListener(listener);
        return () => browser.tabs.onZoomChange.removeListener(listener);
    },
    port: Effect.fn('Scripting.port')(function* <Incoming extends Schema.Top, Outgoing extends Schema.Top = Incoming>(port: chrome.runtime.Port, incoming: Incoming, { outgoing, capacity = 64 }: { readonly outgoing?: Outgoing; readonly capacity?: number } = {}) {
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
        const encode = outgoing === undefined ? (message: Outgoing['Type']) => Effect.succeed<unknown>(message) : Schema.encodeEffect(outgoing);
        return {
            port,
            messages: Stream.mapEffect(Stream.fromQueue(queue), (message) => decode(message)),
            send: (message: Outgoing['Type']) => Effect.flatMap(encode(message), (payload) => Effect.try({ try: () => port.postMessage(payload), catch: ExtensionError.from({ _tag: 'Unavailable' }, port.name) }).pipe(Effect.asVoid)),
        };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scripting };
