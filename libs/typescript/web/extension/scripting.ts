import { type Cause, Effect, Function, Match, Predicate, Queue, Schema, type Scope, Stream, UndefinedOr } from 'effect';
import { ExtensionError } from '#/errors';
import { ExtensionEvents } from '#/events';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Scripting = {
    inject: Effect.fn('Scripting.inject')(function* <Args extends unknown[] = [], R = unknown>(
        target: chrome.scripting.InjectionTarget,
        entry: { readonly world?: `${chrome.scripting.ExecutionWorld}`; readonly injectImmediately?: boolean } & (
            | { readonly kind: 'script'; readonly file: string }
            | { readonly kind: 'injection'; readonly func: () => R; readonly args?: never }
            | { readonly kind: 'injection'; readonly func: (...args: Args) => R; readonly args: [...NoInfer<Args>] }
            | { readonly kind: 'injection'; readonly func: (...args: Args) => R; readonly args: (zoom: number) => [...NoInfer<Args>] }
        ),
    ) {
        const zoom = ExtensionError.call('tab zoom', () => browser.tabs.getZoom(target.tabId));
        const base = { target, injectImmediately: entry.injectImmediately ?? true, ...UndefinedOr.map(entry.world, (world) => ({ world })) };
        const execute = (injection: chrome.scripting.ScriptInjection<Args, R>) => ExtensionError.call('execute script', () => browser.scripting.executeScript(injection));
        const independent = (injection: chrome.scripting.ScriptInjection<Args, R>) => Effect.all({ zoom, results: execute(injection) }, { concurrency: 'unbounded' });
        return yield* Match.value(entry).pipe(
            Match.discriminatorsExhaustive('kind')({
                script: ({ file }) => independent({ ...base, files: [file] }),
                injection: ({ func, args }) => (Predicate.isFunction(args) ? Effect.flatMap(zoom, (factor) => Effect.map(execute({ ...base, func, args: args(factor) }), (results) => ({ zoom: factor, results }))) : independent({ ...base, func, ...UndefinedOr.map(args, (resolved) => ({ args: resolved })) })),
            }),
        );
    }),
    forwardZoom: (): Effect.Effect<void, never, Scope.Scope> =>
        ExtensionEvents.listen(browser.tabs.onZoomChange, ({ tabId, newZoomFactor }) => {
            browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor }).catch(Function.constVoid);
        }),
    port: Effect.fn('Scripting.port')(function* <
        P extends { readonly name: string; readonly onMessage: Parameters<typeof ExtensionEvents.listen<[message: unknown]>>[0]; readonly onDisconnect: Parameters<typeof ExtensionEvents.listen<[]>>[0]; readonly postMessage: (message: unknown) => void; readonly disconnect: () => void },
        Incoming extends Schema.Top,
        Outgoing extends Schema.Top = Incoming,
    >(port: P, incoming: Incoming, { outgoing, onDecodeError }: { readonly outgoing?: Outgoing; readonly onDecodeError?: (message: unknown, cause: Schema.SchemaError) => void } = {}) {
        const queue = yield* Queue.unbounded<unknown, Cause.Done>();
        yield* Effect.addFinalizer(() =>
            Effect.sync(() => {
                Queue.endUnsafe(queue);
                port.disconnect();
            }),
        );
        yield* ExtensionEvents.listen(port.onMessage, (message) => {
            Queue.offerUnsafe(queue, message);
        });
        yield* ExtensionEvents.listen(port.onDisconnect, () => {
            Queue.endUnsafe(queue);
        });
        const encode = outgoing === undefined ? Effect.succeed : Schema.encodeEffect(outgoing);
        const decode = Schema.decodeUnknownEffect(incoming);
        return {
            port,
            messages: Stream.fromQueue(queue).pipe(
                Stream.filterMapEffect((message) =>
                    decode(message).pipe(
                        Effect.tapError((error) => (onDecodeError === undefined ? Effect.logWarning('Dropped malformed port message').pipe(Effect.annotateLogs({ port: port.name, error })) : Effect.sync(() => onDecodeError(message, error)))),
                        Effect.result,
                    ),
                ),
            ),
            send: (message: Outgoing['Type']) => Effect.flatMap(encode(message), (payload) => ExtensionError.try(port.name, () => port.postMessage(payload), { _tag: 'Unavailable' })),
        };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scripting };
