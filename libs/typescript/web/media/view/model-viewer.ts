import { MotionPolicy } from '@rasm/web-motion/policy';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Cause, Effect, Function, Option, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import { LoadState } from '#/view/load-state';
import { Picture } from '#/view/picture';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ ...LoadState.cases, Revealed: { width: Schema.Finite }, PreferredMotion: { reduced: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ModelViewerElement = Html.customElement({ tag: 'model-viewer', events: { load: Schema.Struct({}), error: Schema.Struct({}) } });

const loadElement = Effect.tryPromise({ try: () => import('@google/model-viewer'), catch: WebMediaError.from({ _tag: 'Unavailable' }, '@google/model-viewer') });

const ModelReveal = Mount.makeStream('ModelReveal', {}, (node: HTMLElement) =>
    HtmlMount.onScreen(node, {}).pipe(
        Stream.filter(Function.identity),
        Stream.take(1),
        Stream.flatMap(() =>
            Stream.concat(
                Stream.succeed<typeof Message.Type | Component.Noop>(Message.Revealed({ width: node.getBoundingClientRect().width })),
                Stream.fromEffect(
                    loadElement.pipe(
                        Effect.as(Component.noop),
                        Effect.catch((error) => error.pipe(Cause.fail, Effect.logWarning, Effect.as(Message.FailedLoad()))),
                    ),
                ),
            ),
        ),
    ),
);

const ModelViewer = Html.component({
    name: 'ModelViewer',
    props: Schema.Struct({ model: Schema.Struct(Struct.pick(MediaAsset.cases.model.fields, ['color', 'placeholder'])), src: Schema.String, poster: Schema.optionalKey(Picture.Still), alt: Schema.NonEmptyString, ar: Schema.Boolean }),
    model: Schema.Struct({ ...LoadState.fields, revealed: Schema.Option(Schema.Finite), reduced: Schema.Boolean }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true }, motion: { provider: MotionPolicy, optional: true } },
}).make({
    init: () => ({ ...LoadState.initial, revealed: Option.none(), reduced: true }),
    onPropsChange: LoadState.reload(Struct.get('src')),
    update: ($, message) => Message.matchOrElse(message, { Revealed: ({ width }) => $.evolve({ revealed: Option.some(width) }), PreferredMotion: ({ reduced }) => $.evolve({ reduced }) }, (loading) => $.evolve(LoadState.next($.model, loading))),
    subscriptions: ({ model }) => [LoadState.reconnected(model), HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.PreferredMotion({ reduced }))],
    view: (h, state) => {
        const { model, src, poster, alt, ar } = h.props;
        return state.status === 'error'
            ? LoadState.failure(h, { kind: 'model', name: alt, href: src, extent: undefined, locale: h.reads.locale })
            : ModelViewerElement(h)
                  .key(`${state.attempt}`)
                  .attrs({ src, alt, 'camera-controls': '', 'touch-action': 'pan-y', ar: ar ? '' : undefined, 'auto-rotate': state.reduced || (h.reads.motion ?? 'system') !== 'system' ? undefined : '', class: 'part-root part-ModelViewer-root' })
                  .on('error', Message.FailedLoad())
                  .onMount(ModelReveal())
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
