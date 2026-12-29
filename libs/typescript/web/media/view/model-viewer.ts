import { MotionPolicy } from '@rasm/web-motion/policy';
import { Localized } from '@rasm/web-ui/localized';
import { Effect, Option, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import { LoadState } from '#/view/load-state';
import { Picture } from '#/view/picture';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ ...LoadState.cases, Revealed: { width: Schema.Finite }, PreferredMotion: { reduced: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ModelViewerElement = Html.customElement({ tag: 'model-viewer', events: { load: Schema.Struct({}), error: Schema.Struct({}) } });

const loadElement = Stream.fromEffectDrain(Effect.tryPromise({ try: () => import('@google/model-viewer'), catch: WebMediaError.from({ _tag: 'Unavailable' }, '@google/model-viewer') })).pipe(
    Stream.tapError(Effect.logWarning),
    Stream.orElseSucceed(() => Message.FailedLoad()),
);

const ModelReveal = Mount.makeStream('ModelReveal', {}, (node: HTMLElement) => Stream.flatMap(LoadState.firstReveal(node), () => Stream.prepend(loadElement, [Message.Revealed({ width: node.getBoundingClientRect().width })])));

const ModelViewer = Html.component({
    name: 'ModelViewer',
    props: Schema.Struct({ model: Schema.Struct(Struct.pick(MediaAsset.cases.model.fields, ['color', 'placeholder'])), src: Schema.String, poster: Schema.optionalKey(Picture.Still), alt: Schema.NonEmptyString, ar: Schema.Boolean }),
    model: Schema.Struct({ ...LoadState.fields, revealed: Schema.Option(Schema.Finite), reduced: Schema.Boolean }),
    message: Message,
    reads: { ...Localized.reads, motion: { provider: MotionPolicy, optional: true } },
}).make({
    init: () => ({ ...LoadState.initial, revealed: Option.none(), reduced: true }),
    onPropsChange: LoadState.reload(Struct.get('src')),
    update: ($, message) => Message.matchOrElse(message, { Revealed: ({ width }) => $.evolve({ revealed: Option.some(width) }), PreferredMotion: ({ reduced }) => $.evolve({ reduced }) }, (loading) => $.evolve(LoadState.next($.model, loading))),
    subscriptions: ({ model }) => [LoadState.reconnected(model), HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.PreferredMotion({ reduced }))],
    view: (h, state) => {
        const { model, src, poster, alt, ar } = h.props;
        return state.status === 'error'
            ? LoadState.failure(h, { kind: 'model', name: alt, href: src, locale: h.reads.locale })
            : ModelViewerElement(h)
                  .key(`${state.attempt}`)
                  .attrs({ src, alt, 'camera-controls': '', 'touch-action': 'pan-y', ar: ar ? '' : undefined, 'auto-rotate': state.reduced || (h.reads.motion ?? 'system') !== 'system' ? undefined : '', class: 'part-root part-ModelViewer-root' })
                  .on('load', Message.Loaded())
                  .on('error', Message.FailedLoad())
                  .onMount(ModelReveal())
                  .style(MediaAsset.placeholderStyle(model))
                  .children(Picture.poster(h, poster, Option.getOrUndefined(state.revealed)));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ModelViewer };
