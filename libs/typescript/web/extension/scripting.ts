import { type Cause, Effect, Function, Match, Predicate, Queue, Result, Schema, type Scope, Stream, UndefinedOr } from 'effect';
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
        return yield* Match.value(entry).pipe(
            Match.discriminatorsExhaustive('kind')({
                script: ({ file }) => Effect.all({ zoom, results: execute({ ...base, files: [file] }) }, { concurrency: 'unbounded' }),
                injection: ({ func, args }) =>
                    Predicate.isFunction(args)
                        ? Effect.flatMap(zoom, (factor) => Effect.map(execute({ ...base, func, args: args(factor) }), (results) => ({ zoom: factor, results })))
                        : Effect.all(
                              {
                                  zoom,
                                  results: execute(
                                      UndefinedOr.match(args, {
                                          onUndefined: () => ({ ...base, func }),
                                          onDefined: (resolved) => ({ ...base, func, args: resolved }),
                                      }),
                                  ),
                              },
                              { concurrency: 'unbounded' },
                          ),
            }),
        );
    }),
    forwardZoom: (): Effect.Effect<void, never, Scope.Scope> =>
        ExtensionEvents.listen(browser.tabs.onZoomChange, ({ tabId, newZoomFactor }) => {
            browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor }).catch(Function.constVoid);
        }),
    port: Effect.fn('Scripting.port')(function* <
        P extends {
            readonly name: string;
            readonly onMessage: Parameters<typeof ExtensionEvents.listen<[message: unknown]>>[0];
            readonly onDisconnect: Parameters<typeof ExtensionEvents.listen<[]>>[0];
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
            onDecodeError,
        }: {
            readonly outgoing?: Outgoing;
            readonly onDecodeError?: (message: unknown, cause: Schema.SchemaError) => void;
        } = {},
    ) {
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
        const decode = Schema.decodeUnknownEffect(incoming);
        const post = (payload: unknown): Effect.Effect<void, ExtensionError> => ExtensionError.try(port.name, () => port.postMessage(payload), { _tag: 'Unavailable' });
        const send = UndefinedOr.match(outgoing, {
            onUndefined:
                () =>
                (message: Outgoing['Type']): Effect.Effect<void, ExtensionError | Schema.SchemaError, Outgoing['EncodingServices']> =>
                    post(message),
            onDefined: (schema) => {
                const encode = Schema.encodeEffect(schema);
                return (message: Outgoing['Type']): Effect.Effect<void, ExtensionError | Schema.SchemaError, Outgoing['EncodingServices']> => Effect.flatMap(encode(message), post);
            },
        });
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
            send,
        };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scripting };
