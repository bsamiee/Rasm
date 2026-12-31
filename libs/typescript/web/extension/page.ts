import { Array, Cause, Effect, Option, Queue, Schema, type Scope, Stream } from 'effect';
import { type Component, View } from 'effect/ui';
import { BrowserHost, HtmlMount } from 'effect/ui/html';
import { ExtensionError } from '#/errors';
import { localize } from '#/localize';
import { ExtensionPort } from '#/port';

// --- [VALUES] --------------------------------------------------------------------------

const painted = Effect.callback<void>((resume) => {
    const request = requestAnimationFrame(() => resume(Effect.void));
    return Effect.sync(() => cancelAnimationFrame(request));
});

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionPage {
    static readonly Message = Schema.TaggedUnion({ Painted: {}, Resized: { blockSize: Schema.Finite } });
    static readonly Reply = Schema.Struct({ typed: Schema.String });

    readonly tab: Option.Option<chrome.tabs.Tab>;
    readonly close: Effect.Effect<void>;
    readonly #frame;

    private constructor(tab: Option.Option<chrome.tabs.Tab>, id: number, frame: ExtensionPort<typeof ExtensionPage.Reply, typeof ExtensionPage.Message> | undefined) {
        this.tab = tab;
        this.#frame = frame;
        this.close = frame?.close ?? (id === browser.tabs.TAB_ID_NONE ? Effect.sync(() => globalThis.close()) : Effect.ignore(ExtensionError.call('close tab', () => browser.tabs.remove(id))));
    }

    static readonly current = Effect.gen(function* () {
        const host = yield* ExtensionError.call('host tab', () => browser.tabs.getCurrent(), { _tag: 'Unreadable' });
        const tab = host === undefined ? yield* ExtensionError.call('active tab', () => browser.tabs.query({ active: true, currentWindow: true }), { _tag: 'Unreadable' }).pipe(Effect.map(Array.head)) : Option.some(host);
        const id = host?.id ?? browser.tabs.TAB_ID_NONE;
        const isEmbedded = id !== browser.tabs.TAB_ID_NONE && globalThis.top !== globalThis.window;
        const frame = isEmbedded ? yield* ExtensionError.try('frame port', () => browser.tabs.connect(id, { name: globalThis.window.name, frameId: 0 }), { _tag: 'Unavailable' }).pipe(Effect.flatMap((port) => ExtensionPort.open(port, { incoming: ExtensionPage.Reply, outgoing: ExtensionPage.Message }))) : undefined;
        document.documentElement.toggleAttribute('data-embedded', isEmbedded);
        document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        return new ExtensionPage(tab, id, frame);
    });

    static run<A, E>(program: Effect.Effect<A, E, Scope.Scope>) {
        document.title ||= browser.runtime.getManifest().name;
        localize(document.documentElement);
        const fiber = Effect.runFork(Effect.scoped(program));
        const leave = ({ persisted }: PageTransitionEvent) => (persisted ? undefined : fiber.interruptUnsafe());
        globalThis.addEventListener('pagehide', leave);
        fiber.addObserver(() => globalThis.removeEventListener('pagehide', leave));
        return fiber;
    }

    get isEmbedded() {
        return this.#frame !== undefined;
    }

    get reveal() {
        const frame = this.#frame;
        return frame === undefined
            ? Effect.succeed('')
            : frame.send(ExtensionPage.Message.cases.Painted.make({})).pipe(
                  Effect.andThen(Stream.runHead(frame.messages)),
                  Effect.map((reply) => Option.getOrUndefined(reply)?.typed ?? ''),
              );
    }

    resize(blockSize: number) {
        return this.#frame?.send(ExtensionPage.Message.cases.Resized.make({ blockSize })) ?? Effect.void;
    }

    mount<Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never, E = never, RE = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { onReveal, onEmit, messages = Stream.empty }: { readonly onReveal: (typed: string) => Msg; readonly onEmit: (event: Events) => Effect.Effect<unknown, E, RE>; readonly messages?: Stream.Stream<Msg> },
    ) {
        return Effect.gen({ self: this }, function* () {
            const events = yield* Queue.unbounded<Events, ExtensionError>();
            const root = yield* BrowserHost.mountEffect(component, props, document.body, {
                onEmit: (event) => {
                    Queue.offerUnsafe(events, event);
                },
                fallback: ({ cause }) => {
                    Queue.failCauseUnsafe(events, Cause.map(cause, ExtensionError.from({ _tag: 'Unavailable' }, component.definition.name)));
                    return View.text('');
                },
            });
            const send = (message: Msg) => Effect.sync(() => root.send(message));
            yield* Stream.fromQueue(events).pipe(Stream.mergeEffect(this.#present((typed) => send(onReveal(typed)))), Stream.mergeEffect(Stream.runForEach(messages, send)), Stream.runForEach(onEmit));
        }).pipe(
            Effect.scoped,
            Effect.onError((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : this.close)),
        );
    }

    #present(show: (typed: string) => Effect.Effect<void>) {
        const reveal = Effect.flatMap(this.reveal, show);
        return this.isEmbedded
            ? HtmlMount.size(document.documentElement).pipe(
                  Stream.map(({ height }) => Math.ceil(height)),
                  Stream.filter((height) => height > 0),
                  Stream.changes,
                  Stream.mapEffect((height, index) => Effect.andThen(this.resize(height), index === 0 ? Effect.andThen(painted, reveal) : Effect.void)),
                  Stream.runDrain,
              )
            : reveal;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionPage };
