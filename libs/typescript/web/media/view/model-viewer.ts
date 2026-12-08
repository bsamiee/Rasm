import { Messages } from '@rasm/web-ui/messages';
import { Effect, Function, Option, Schema, Stream } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import { Failure } from '#/view/failure';
import { Picture } from '#/view/picture';

// --- [MODELS] --------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({
    Revealed: { width: Schema.Finite },
    PreferredMotion: { reduced: Schema.Boolean },
    FailedLoad: {},
    ClickedRetry: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const ModelViewerElement = Html.customElement({ tag: 'model-viewer', events: { load: Schema.Struct({}), error: Schema.Struct({}) } });

const define = Effect.tryPromise({ try: () => import('@google/model-viewer'), catch: MediaError.of({ _tag: 'Unavailable' }, '@google/model-viewer') });

const Viewing = Mount.makeStream('ModelViewing', {}, (node: HTMLElement) =>
    HtmlMount.onScreen(node, {}).pipe(
        Stream.filter(Function.identity),
        Stream.take(1),
        Stream.flatMap(() =>
            Stream.concat(
                Stream.succeed<typeof Message.Type | Component.Noop>(Message.Revealed({ width: node.getBoundingClientRect().width })),
                Stream.fromEffect(
                    define.pipe(
                        Effect.as(Component.noop),
                        Effect.catch((error) => Effect.logWarning(error).pipe(Effect.as(Message.FailedLoad()))),
                    ),
                ),
            ),
        ),
    ),
);

const capture = Effect.fn('ModelViewer.capture')(function* (file: File, width: number) {
    yield* define;
    const url = yield* Effect.acquireRelease(
        Effect.sync(() => URL.createObjectURL(file)),
        (held) => Effect.sync(() => URL.revokeObjectURL(held)),
    );
    const element = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const created = document.createElement('model-viewer');
            const side = `${width / devicePixelRatio}px`;
            created.loading = 'eager';
            created.src = url;
            Object.assign(created.style, { position: 'fixed', insetBlockStart: '0', insetInlineStart: '0', inlineSize: side, blockSize: side, opacity: '0', pointerEvents: 'none' });
            document.body.append(created);
            return created;
        }),
        (created) => Effect.sync(() => created.remove()),
    );
    yield* Effect.callback<void, MediaError>((resume, signal) => {
        element.addEventListener('load', () => resume(Effect.void), { signal });
        element.addEventListener('error', () => resume(MediaError.of({ _tag: 'Unreadable' }, file.name)()), { signal });
    });
    return yield* Effect.tryPromise({ try: () => element.toBlob({ mimeType: 'image/png', idealAspect: true }), catch: MediaError.of({ _tag: 'Unreadable' }, file.name) });
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ModelViewer = Object.assign(
    Html.component({
        name: 'ModelViewer',
        props: Schema.Struct({ model: MediaAsset.cases.model, src: Schema.String, poster: Schema.optionalKey(Picture.Still), alt: Schema.NonEmptyString, ar: Schema.Boolean }),
        model: Schema.Struct({ revealed: Schema.Option(Schema.Finite), reduced: Schema.Boolean, attempt: Schema.Int, failed: Schema.Boolean }),
        message: Message,
        reads: { locale: { provider: Messages.Locale, optional: true } },
    }).make({
        init: () => ({ revealed: Option.none(), reduced: true, attempt: 0, failed: false }),
        update: {
            Revealed: ($, { width }) => $.evolve({ revealed: Option.some(width) }),
            PreferredMotion: ($, { reduced }) => $.evolve({ reduced }),
            FailedLoad: ($) => $.evolve({ failed: true }),
            ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1, failed: false }),
        },
        subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.PreferredMotion({ reduced }))],
        view: (h, state) => {
            const { model, src, poster, alt, ar } = h.props;
            return state.failed
                ? Failure(h, { kind: 'model', href: src, extent: undefined, locale: h.reads.locale, retry: Message.ClickedRetry() })
                : ModelViewerElement(h)
                      .key(`${src}:${state.attempt}`)
                      .attrs({ src, alt, 'camera-controls': '', 'touch-action': 'pan-y', ar: ar ? '' : undefined, 'auto-rotate': state.reduced ? undefined : '', 'data-model-viewer': '' })
                      .on('error', Message.FailedLoad())
                      .onMount(Viewing())
                      .style({ '--media-color': model.color, '--media-placeholder': model.placeholder === undefined ? undefined : `url("${model.placeholder.dataUrl()}")` })
                      .children(
                          ...Option.match(Option.all({ width: state.revealed, still: Option.fromUndefinedOr(poster) }), {
                              onNone: () => [],
                              onSome: ({ width, still }) => [h.div.attr('slot', 'poster').children(Picture(h, { key: 'poster', props: { ...still, sizes: `${Math.ceil(width)}px`, priority: 'visible' } }))],
                          }),
                      );
        },
    }),
    { capture },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ModelViewer };
