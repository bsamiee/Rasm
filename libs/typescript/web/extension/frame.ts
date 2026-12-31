import { Array, type Cause, Context, Effect, Function, Layer, Option, Queue, Schema, Stream } from 'effect';
import { type Component, View } from 'effect/ui';
import { BrowserHost, HtmlMount } from 'effect/ui/html';
import { ExtensionError } from '#/errors';
import { ExtensionPort } from '#/port';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = Schema.TaggedUnion({ Painted: {}, Resized: { blockSize: Schema.Finite } });

const Reply = Schema.Struct({ typed: Schema.String });

class ExtensionFrame extends Context.Service<ExtensionFrame>()('@rasm/web-extension/frame/ExtensionFrame', {
    make: Effect.gen(function* () {
        const hostTab = yield* ExtensionError.call('host tab', () => browser.tabs.getCurrent(), { _tag: 'Unreadable' });
        const hostTabId = hostTab?.id;
        return yield* globalThis.top === globalThis.window || hostTab === undefined || hostTabId === undefined
            ? Effect.map(hostTab === undefined ? ExtensionError.call('active tab', () => browser.tabs.query({ active: true, lastFocusedWindow: true }), { _tag: 'Unreadable' }).pipe(Effect.map(Array.head)) : Effect.succeedSome(hostTab), (tab) => ({
                  tab,
                  isEmbedded: false as const,
                  close: hostTabId === undefined ? Effect.sync(() => globalThis.close()) : Effect.ignore(ExtensionError.call('close tab', () => browser.tabs.remove(hostTabId))),
              }))
            : ExtensionError.try('frame port', () => browser.tabs.connect(hostTabId, { name: globalThis.window.name, frameId: 0 }), { _tag: 'Unavailable' }).pipe(
                  Effect.flatMap((port) => ExtensionPort.open(port, { incoming: Reply, outgoing: Message })),
                  Effect.map(({ messages, send, close }) => ({
                      tab: Option.some(hostTab),
                      isEmbedded: true as const,
                      reveal: send(Message.cases.Painted.make({})).pipe(Effect.andThen(Stream.runHead(messages)), Effect.map(Option.match({ onNone: Function.constant(''), onSome: ({ typed }) => typed })), Effect.orElseSucceed(Function.constant(''))),
                      resize: (blockSize: number) => Effect.ignore(send(Message.cases.Resized.make({ blockSize }))),
                      close,
                  })),
              );
    }).pipe(
        Effect.tap(({ isEmbedded }) =>
            Effect.sync(() => {
                const { documentElement } = document;
                documentElement.toggleAttribute('data-embedded', isEmbedded);
                documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
            }),
        ),
    ),
}) {
    static readonly Message = Message;

    static readonly Reply = Reply;

    static readonly layer = Layer.effect(this, this.make);

    static readonly run = Effect.fn('ExtensionFrame.run')(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { onReveal, onEmit, messages = Stream.empty }: { readonly onReveal: (typed: string) => Msg; readonly onEmit: (event: Events) => Effect.Effect<unknown>; readonly messages?: Stream.Stream<Msg> },
    ) {
        const frame = yield* ExtensionFrame;
        const events = yield* Queue.unbounded<Events, Cause.Done>();
        const root = yield* BrowserHost.mountEffect(component, props, document.body, {
            onEmit: (event) => {
                Queue.offerUnsafe(events, event);
            },
            fallback: () => {
                Queue.endUnsafe(events);
                return View.text('');
            },
        });
        const send = (message: Msg) => Effect.sync(() => root.send(message));
        const painted = Effect.callback<void>((resume) => {
            const request = requestAnimationFrame(() => resume(Effect.void));
            return Effect.sync(() => cancelAnimationFrame(request));
        });
        const show = (typed: string) => send(onReveal(typed));
        yield* frame.isEmbedded
            ? HtmlMount.size(document.documentElement).pipe(
                  Stream.filter(({ height }) => height > 0),
                  Stream.mapEffect(({ height }, index) => Effect.andThen(frame.resize(Math.ceil(height)), index === 0 ? painted.pipe(Effect.andThen(frame.reveal), Effect.flatMap(show)) : Effect.void)),
                  Stream.runDrain,
                  Effect.forkScoped,
              )
            : show('');
        yield* Effect.forkScoped(Stream.runForEach(messages, send));
        yield* Stream.runForEach(Stream.fromQueue(events), onEmit);
        yield* frame.close;
    }, Effect.scoped);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionFrame };
