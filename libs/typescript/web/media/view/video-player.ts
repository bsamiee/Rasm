import { translate } from '@rasm/format/translate';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Cause, Effect, Function, Match, Number, Option, Order, Queue, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import { Alt } from '#/view/alt';
import { Load } from '#/view/media-load';
import { Picture } from '#/view/picture';
import { Playback } from '#/view/playback';

// --- [VALUES] --------------------------------------------------------------------------

const messages = translate('en', { motion: 'Background motion' }, { fa: { motion: 'حرکت پس‌زمینه' }, ar: { motion: 'حركة الخلفية' } });

// --- [TYPES] ---------------------------------------------------------------------------

const Presentation = Schema.TaggedUnion({ Inline: { label: Schema.NonEmptyString, controls: Schema.Literals(['native', 'branded']) }, Ambient: {}, Still: { alt: Alt } });

const Source = Schema.TaggedUnion({ Progressive: { src: Schema.String }, Hls: { src: Schema.String } });

const Track = Schema.Struct({ kind: Schema.Literals(['captions', 'subtitles', 'descriptions']), src: Schema.String, srclang: Schema.NonEmptyString, label: Schema.NonEmptyString });

const Tree = Schema.TaggedUnion({ Native: { label: Schema.NonEmptyString }, Pending: { label: Schema.NonEmptyString }, Branded: { label: Schema.NonEmptyString }, Ambient: {}, Still: { alt: Alt } });

const Extent = Schema.Struct({ width: Schema.Finite, density: Schema.Finite });

const Skin = Schema.Literals(['pending', 'loaded', 'declined']);

const Message = UiSchema.TaggedEnum({ ...Load.cases, Revealed: { extent: Extent }, LoadedSkin: {}, DeclinedSkin: {}, Blocked: {}, Heard: { event: Playback }, PreferredMotion: { reduced: Schema.Boolean }, ToggledMotion: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const VideoPlayerElement = Html.customElement({ tag: 'video-player' });

const VideoSkinElement = Html.customElement({ tag: 'video-skin' });

const resolveInlineTree = Match.type<{ readonly label: string; readonly controls: typeof Presentation.cases.Inline.fields.controls.Type; readonly skin: typeof Skin.Type }>().pipe(
    Match.when({ controls: 'branded', skin: 'loaded' }, ({ label }) => Tree.cases.Branded.make({ label })),
    Match.when({ controls: 'branded', skin: 'pending' }, ({ label }) => Tree.cases.Pending.make({ label })),
    Match.orElse(({ label }) => Tree.cases.Native.make({ label })),
);

const Playing = Mount.makeStream('VideoPlaying', { args: { source: Source, skin: Schema.Boolean, active: Schema.Boolean, presentation: Presentation, motion: Schema.Boolean } }, (node: HTMLVideoElement, { source, skin }, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const seen = yield* Stream.share(HtmlMount.onScreen(node, {}), { capacity: 'unbounded', replay: 1 });
            const revealed = seen.pipe(Stream.filter(Function.identity), Stream.take(1));
            const attached = Source.match(source, {
                Progressive: () => Stream.empty,
                Hls: ({ src }) =>
                    node.canPlayType('application/vnd.apple.mpegurl') === ''
                        ? Stream.callback<{ readonly fatal: boolean }, WebMediaError>((queue) =>
                              Effect.gen(function* () {
                                  const { default: Hls } = yield* Effect.tryPromise({ try: () => import('hls.js'), catch: WebMediaError.from({ _tag: 'Unavailable' }, 'hls.js') });
                                  yield* Effect.filterOrFail(Effect.sync(Hls.isSupported), Function.identity, () => WebMediaError.of({ _tag: 'Unsupported' }, src));
                                  const player = yield* Effect.acquireRelease(
                                      Effect.sync(() => new Hls()),
                                      (held) => Effect.sync(() => held.destroy()),
                                  );
                                  player.on(Hls.Events.ERROR, (_, data) => {
                                      Queue.offerUnsafe(queue, data);
                                  });
                                  player.loadSource(src);
                                  player.attachMedia(node);
                              }),
                          ).pipe(
                              Stream.filter(({ fatal }) => fatal),
                              Stream.take(1),
                              Stream.as(Message.FailedLoad()),
                              Stream.tapError(Effect.logWarning),
                              Stream.orElseSucceed(() => Message.FailedLoad()),
                          )
                        : Stream.sync(() => node.setAttribute('src', src)).pipe(Stream.drain),
            });
            const skinned = Effect.all(
                [
                    Effect.tryPromise({ try: () => import('@videojs/html/video/player'), catch: WebMediaError.from({ _tag: 'Unavailable' }, '@videojs/html/video/player') }),
                    Effect.tryPromise({ try: () => import('@videojs/html/video/skin'), catch: WebMediaError.from({ _tag: 'Unavailable' }, '@videojs/html/video/skin') }),
                ],
                { concurrency: 'unbounded' },
            ).pipe(
                Effect.map(() => (node.played.length > 0 ? Message.DeclinedSkin() : Message.LoadedSkin())),
                Effect.catch((error) => error.pipe(Cause.fail, Effect.logWarning, Effect.as(Message.DeclinedSkin()))),
            );
            const hold = Effect.succeed(Component.noop);
            const pause = Effect.sync(() => node.pause()).pipe(Effect.as(Component.noop));
            const play = Effect.tryPromise({
                try: () => {
                    node.muted = true;
                    return node.play();
                },
                catch: WebMediaError.from({ _tag: 'Unavailable' }, source.src),
            }).pipe(
                Effect.as<typeof Message.Type | Component.Noop>(Component.noop),
                Effect.catch((error) => error.pipe(Cause.fail, Effect.logInfo, Effect.as(Message.Blocked()))),
            );
            return Stream.mergeAll<typeof Message.Type | Component.Noop, never, never>(
                [
                    revealed.pipe(Stream.map(() => Message.Revealed({ extent: { width: node.getBoundingClientRect().width, density: devicePixelRatio } }))),
                    revealed.pipe(Stream.flatMap(() => attached)),
                    skin ? revealed.pipe(Stream.mapEffect(() => skinned)) : Stream.empty,
                    Stream.zipLatest(seen, changes).pipe(Stream.mapEffect(([visible, { active, presentation, motion }]) => Presentation.match(presentation, { Inline: () => (visible && active ? hold : pause), Ambient: () => (visible && active && motion ? play : pause), Still: () => pause }))),
                    Stream.map(Playback.stream(node), (event) => Message.Heard({ event })),
                    Stream.fromEventListener(node, 'error', { capture: true }).pipe(Stream.take(1), Stream.as(Message.FailedLoad())),
                ],
                { concurrency: 'unbounded' },
            );
        }),
    ),
);

const VideoPlayer = Object.assign(
    Html.component({
        name: 'VideoPlayer',
        props: Schema.Struct({
            id: Schema.optionalKey(Schema.NonEmptyString),
            video: Schema.Struct(Struct.pick(MediaAsset.cases.video.fields, ['width', 'height', 'color', 'placeholder'])),
            source: Source,
            poster: Schema.optionalKey(Picture.Still),
            presentation: Presentation,
            active: Schema.Boolean,
            tracks: Schema.Array(Track),
        }),
        model: Schema.Struct({ ...Load.fields, revealed: Schema.Option(Extent), skin: Skin, motion: Schema.Boolean }),
        message: Message,
        events: Playback,
        reads: { locale: { provider: LocaleProvider, optional: true }, motion: { provider: MotionPolicy, optional: true, onChange: (policy) => Message.PreferredMotion({ reduced: policy !== 'system' }) } },
    }).make({
        init: () => ({ ...Load.initial, revealed: Option.none(), skin: 'pending' as const, motion: false }),
        onPropsChange: Load.reload(({ source }) => source.src),
        update: ($, message) =>
            Message.matchOrElse(
                message,
                {
                    Revealed: ({ extent }) => $.evolve({ revealed: Option.some(extent) }),
                    LoadedSkin: () => $.evolve({ skin: 'loaded' }),
                    DeclinedSkin: () => $.evolve({ skin: 'declined' }),
                    Blocked: () => $.evolve({ motion: false }),
                    Heard: ({ event }) => $.emit(event),
                    PreferredMotion: ({ reduced }) => $.evolve({ motion: !reduced && ($.reads.motion ?? 'system') === 'system' }),
                    ToggledMotion: () => $.evolve({ motion: !$.model.motion }),
                },
                (loading) => $.evolve(Load.next($.model, loading)),
            ),
        subscriptions: ({ props, model }) => [Load.reconnected(model), Presentation.guards.Ambient(props.presentation) && HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.PreferredMotion({ reduced }))],
        view: (h, model) => {
            const { id, video, source, poster, presentation, active, tracks } = h.props;
            const tree = Presentation.match(presentation, { Inline: ({ label, controls }) => resolveInlineTree({ label, controls, skin: model.skin }), Ambient: () => Tree.cases.Ambient.make({}), Still: ({ alt }) => Tree.cases.Still.make({ alt }) });
            const shown = Option.all({ extent: model.revealed, still: Option.fromUndefinedOr(poster) });
            const still = shown.pipe(
                Option.map(({ extent: { width, density }, still: { image, src, sources } }) => {
                    const ladder = Array.sort(
                        Array.append(
                            Array.filter(sources, ({ mime }) => mime === image.mime),
                            { width: image.width, mime: image.mime, src },
                        ),
                        Order.mapInput(Number.Order, (rung: { readonly width: number }) => rung.width),
                    );
                    return Option.getOrElse(
                        Array.findFirst(ladder, (rung) => rung.width >= width * density),
                        () => Array.lastNonEmpty(ladder),
                    ).src;
                }),
                Option.getOrUndefined,
            );
            const preload = (ready: 'auto' | 'metadata') => Option.match(model.revealed, { onNone: () => 'none' as const, onSome: () => ready });
            const element = (attributes: Html.Attributes) =>
                h.video
                    .key(`${model.attempt}`)
                    .attrs({ id, src: Source.match(source, { Progressive: ({ src }) => src, Hls: () => undefined }), width: `${video.width}`, height: `${video.height}`, playsinline: '', ...attributes })
                    .style({ '--media-color': video.color, '--media-placeholder': video.placeholder === undefined ? undefined : `url("${video.placeholder.dataUrl()}")` })
                    .onMount(Playing({ source, skin: Tree.guards.Pending(tree), active, presentation, motion: model.motion }))
                    .children(tracks.map(({ kind, src, srclang, label }) => h.track.attrs({ kind, src, srclang, label })));
            const native = ({ label }: { readonly label: string }) => h.div.attr('data-video-player', 'native').children(element({ 'aria-label': label, controls: '', preload: preload('metadata'), poster: still }));
            return model.status === 'failed'
                ? Load.failure(h, { kind: 'video', name: Presentation.guards.Inline(presentation) ? presentation.label : undefined, href: source.src, extent: video, locale: h.reads.locale })
                : Tree.match(tree, {
                      Native: native,
                      Pending: native,
                      Still: ({ alt }) => h.div.attr('data-video-player', 'still').children(element({ ...Alt.match(alt, { Decorative: (): Html.Attributes => ({ 'aria-hidden': 'true' }), Described: ({ text }): Html.Attributes => ({ 'aria-label': text }) }), muted: '', preload: preload('metadata'), poster: still })),
                      Branded: ({ label }) =>
                          h.div.attr('data-video-player', 'branded').children(
                              VideoPlayerElement(h).children(
                                  VideoSkinElement(h)
                                      .style({ aspectRatio: `${video.width} / ${video.height}` })
                                      .children(
                                          element({ 'aria-label': label, preload: preload('metadata') }),
                                          ...shown.pipe(
                                              Option.map(({ extent, still: framed }) => h.div.attr('slot', 'poster').children(Picture(h, { key: 'poster', props: { ...framed, sizes: `${Math.ceil(extent.width)}px`, priority: 'visible' } }))),
                                              Option.toArray,
                                          ),
                                      ),
                              ),
                          ),
                      Ambient: () =>
                          h.div.attr('data-video-player', 'ambient').children(
                              element({ 'aria-hidden': 'true', muted: '', loop: '', preload: preload(model.motion ? 'auto' : 'metadata'), poster: still }),
                              h.button
                                  .attrs({ type: 'button', 'aria-pressed': model.motion ? 'true' : 'false', 'data-video-motion': '' })
                                  .on('click', Message.ToggledMotion())
                                  .children(messages(h.reads.locale).motion),
                          ),
                  });
        },
    }),
    { Presentation, Source, Track },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { VideoPlayer };
