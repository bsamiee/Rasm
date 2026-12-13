import { Messages } from '@rasm/web-ui/messages';
import { Cause, Effect, Function, Option, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import { Load } from '#/view/media-load';
import { Picture } from '#/view/picture';

// --- [MODELS] --------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({
    ...Load.cases,
    Revealed: { width: Schema.Finite },
    PreferredMotion: { reduced: Schema.Boolean },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const ModelViewerElement = Html.customElement({ tag: 'model-viewer', events: { load: Schema.Struct({}), error: Schema.Struct({}) } });

const define = Effect.tryPromise({ try: () => import('@google/model-viewer'), catch: MediaError.from({ _tag: 'Unavailable' }, '@google/model-viewer') });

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
                        Effect.catch((error) => error.pipe(Cause.fail, Effect.logWarning, Effect.as(Message.FailedLoad()))),
                    ),
                ),
            ),
        ),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ModelViewer = Html.component({
    name: 'ModelViewer',
    props: Schema.Struct({ model: MediaAsset.cases.model, src: Schema.String, poster: Schema.optionalKey(Picture.Still), alt: Schema.NonEmptyString, ar: Schema.Boolean }),
    model: Schema.Struct({ ...Load.fields, revealed: Schema.Option(Schema.Finite), reduced: Schema.Boolean }),
    message: Message,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => ({ ...Load.initial, revealed: Option.none(), reduced: true }),
    onPropsChange: Load.reload(Struct.get('src')),
    update: {
        ...Load.update,
        Revealed: ($, { width }) => $.evolve({ revealed: Option.some(width) }),
        PreferredMotion: ($, { reduced }) => $.evolve({ reduced }),
    },
    subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.PreferredMotion({ reduced }))],
    view: (h, state) => {
        const { model, src, poster, alt, ar } = h.props;
        return state.status === 'failed'
            ? Load.failure(h, { kind: 'model', href: src, extent: undefined, locale: h.reads.locale })
            : ModelViewerElement(h)
                  .key(`${state.attempt}`)
                  .attrs({ src, alt, 'camera-controls': '', 'touch-action': 'pan-y', ar: ar ? '' : undefined, 'auto-rotate': state.reduced ? undefined : '', 'data-model-viewer': '' })
                  .on('error', Message.FailedLoad())
                  .onMount(Viewing())
                  .style({ '--media-color': model.color, '--media-placeholder': model.placeholder === undefined ? undefined : `url("${model.placeholder.dataUrl()}")` })
                  .children(
                      ...Option.all({ width: state.revealed, still: Option.fromUndefinedOr(poster) }).pipe(
                          Option.map(({ width, still }) => h.div.attr('slot', 'poster').children(Picture(h, { key: 'poster', props: { ...still, sizes: `${Math.ceil(width)}px`, priority: 'visible' } }))),
                          Option.toArray,
                      ),
                  );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ModelViewer };
