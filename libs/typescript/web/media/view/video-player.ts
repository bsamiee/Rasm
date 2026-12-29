import { translate } from '@rasm/intl/translate';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { Localized } from '@rasm/web-ui/localized';
import { Cause, Effect, Function, Option, Queue, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import { Alt } from '#/view/alt';
import { LoadState } from '#/view/load-state';
import { Picture } from '#/view/picture';
import { Playback } from '#/view/playback';

// --- [VALUES] --------------------------------------------------------------------------

const localization = translate('en', { motion: 'Background motion' }, { fa: { motion: 'حرکت پس‌زمینه' }, ar: { motion: 'حركة الخلفية' } });

// --- [TYPES] ---------------------------------------------------------------------------

const Presentation = Schema.TaggedUnion({ Inline: { label: Schema.NonEmptyString, controls: Schema.Literals(['native', 'skin']) }, Background: {}, Still: { alt: Alt } });

const Source = Schema.TaggedUnion({ Progressive: { src: Schema.String }, Hls: { src: Schema.String } });

const Track = Schema.Struct({ kind: Schema.Literals(['captions', 'subtitles', 'descriptions']), src: Schema.String, srclang: Schema.NonEmptyString, label: Schema.NonEmptyString });

const Extent = Schema.Struct({ width: Schema.Finite, density: Schema.Finite });

const Message = UiSchema.TaggedEnum({ ...LoadState.cases, Revealed: { extent: Extent }, LoadedSkin: {}, DeclinedSkin: {}, Blocked: {}, Heard: { event: Playback }, PreferredMotion: { reduced: Schema.Boolean }, ToggledMotion: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const VideoPlayerElement = Html.customElement({ tag: 'video-player' });

const VideoSkinElement = Html.customElement({ tag: 'video-skin' });

const SkinTextElement = Html.customElement({ tag: 'media-i18n' });

const skinModules = Effect.tryPromise({ try: () => Promise.all([import('@videojs/html/video/player'), import('@videojs/html/video/skin'), import('@videojs/html/i18n')]), catch: WebMediaError.from({ _tag: 'Unavailable' }, '@videojs/html') });

const VideoPlayback = Mount.makeStream('VideoPlayback', { args: { source: Source, skin: Schema.Boolean, active: Schema.Boolean, presentation: Presentation, motion: Schema.Boolean } }, (node: HTMLVideoElement, { source, skin }, changes) =>
    SynchronousStream.unwrap(
        Effect.gen(function* () {
            const visibility = yield* Stream.share(HtmlMount.onScreen(node, {}), { capacity: 'unbounded', replay: 1 });
            const firstReveal = LoadState.firstReveal(node, visibility);
            const sourceEvents = Source.match(source, {
                Progressive: () => Stream.empty,
                Hls: ({ src }) =>
                    node.canPlayType('application/vnd.apple.mpegurl') === ''
                        ? Stream.callback<boolean, WebMediaError>((queue) =>
                              Effect.gen(function* () {
                                  const { default: Hls } = yield* Effect.tryPromise({ try: () => import('hls.js'), catch: WebMediaError.from({ _tag: 'Unavailable' }, 'hls.js') });
                                  yield* Effect.filterOrFail(Effect.sync(Hls.isSupported), Function.identity, () => WebMediaError.of({ _tag: 'Unsupported' }, src));
                                  const player = yield* Effect.acquireRelease(
                                      Effect.sync(() => new Hls()),
                                      (hls) => Effect.sync(() => hls.destroy()),
                                  );
                                  player.on(Hls.Events.ERROR, (_, { fatal }) => {
                                      Queue.offerUnsafe(queue, fatal);
                                  });
                                  player.loadSource(src);
                                  player.attachMedia(node);
                              }),
                          ).pipe(
                              Stream.filter(Function.identity),
                              Stream.take(1),
                              Stream.as(Message.FailedLoad()),
                              Stream.tapError(Effect.logWarning),
                              Stream.orElseSucceed(() => Message.FailedLoad()),
                          )
                        : Stream.fromEffectDrain(Effect.sync(() => node.setAttribute('src', src))),
            });
            const loadSkin = skinModules.pipe(
                Effect.map(() => (node.played.length > 0 ? Message.DeclinedSkin() : Message.LoadedSkin())),
                Effect.catch((error) => error.pipe(Cause.fail, Effect.logWarning, Effect.as(Message.DeclinedSkin()))),
            );
            const keepPlaying = Effect.succeed(Component.noop);
            const pause = Effect.sync(() => node.pause()).pipe(Effect.as(Component.noop));
            const play = Effect.tryPromise({ try: () => Object.assign(node, { muted: true } satisfies Partial<HTMLVideoElement>).play(), catch: WebMediaError.from({ _tag: 'Unavailable' }, source.src) }).pipe(
                Effect.as<typeof Message.Type | Component.Noop>(Component.noop),
                Effect.catch((error) => error.pipe(Cause.fail, Effect.logInfo, Effect.as(Message.Blocked()))),
            );
            return SynchronousStream.merge<typeof Message.Type | Component.Noop, never, never>([
                firstReveal.pipe(Stream.map(() => Message.Revealed({ extent: { width: node.getBoundingClientRect().width, density: devicePixelRatio } }))),
                firstReveal.pipe(Stream.flatMap(() => sourceEvents)),
                skin ? firstReveal.pipe(Stream.mapEffect(() => loadSkin)) : Stream.empty,
                Stream.zipLatest(visibility, changes).pipe(Stream.mapEffect(([visible, { active, presentation, motion }]) => (visible && active ? Presentation.match(presentation, { Inline: () => keepPlaying, Background: () => (motion ? play : pause), Still: () => pause }) : pause))),
                Stream.map(Playback.stream(node), (event) => Message.Heard({ event })),
                LoadState.failed(node),
            ]);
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
        model: Schema.Struct({ ...LoadState.fields, revealed: Schema.Option(Extent), skin: Schema.Literals(['loading', 'loaded', 'unavailable']), motion: Schema.Boolean }),
        message: Message,
        events: Playback,
        reads: { ...Localized.reads, motion: { provider: MotionPolicy, optional: true, onChange: (policy) => Message.PreferredMotion({ reduced: policy !== 'system' }) } },
    }).make({
        init: () => ({ ...LoadState.initial, revealed: Option.none(), skin: 'loading' as const, motion: false }),
        onPropsChange: LoadState.reload(Struct.get('source')),
        update: ($, message) =>
            Message.matchOrElse(
                message,
                {
                    Revealed: ({ extent }) => $.evolve({ revealed: Option.some(extent) }),
                    LoadedSkin: () => $.evolve({ skin: 'loaded' }),
                    DeclinedSkin: () => $.evolve({ skin: 'unavailable' }),
                    Blocked: () => $.evolve({ motion: false }),
                    Heard: ({ event }) => $.emit(event),
                    PreferredMotion: ({ reduced }) => $.evolve({ motion: !reduced && ($.reads.motion ?? 'system') === 'system' }),
                    ToggledMotion: () => $.evolve({ motion: !$.model.motion }),
                },
                (loading) => $.evolve(LoadState.next($.model, loading)),
            ),
        subscriptions: ({ props, model }) => [LoadState.reconnected(model), Presentation.guards.Background(props.presentation) && HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.PreferredMotion({ reduced }))],
        view: (h, model) => {
            const { id, video, source, poster, presentation, active, tracks } = h.props;
            const skin = Presentation.guards.Inline(presentation) && presentation.controls === 'skin';
            const root = (playback: string) => h.div.attrs({ class: 'part-root part-VideoPlayer-root', 'data-playback': playback });
            const extent = Option.getOrUndefined(model.revealed);
            const posterUrl = poster !== undefined && extent !== undefined ? Picture.source(poster, extent.width * extent.density) : undefined;
            const preload = extent === undefined ? 'none' : 'metadata';
            const element = (attributes: Html.Attributes) =>
                h.video
                    .key(`${model.attempt}`)
                    .attrs({ id, src: Source.guards.Progressive(source) ? source.src : undefined, width: `${video.width}`, height: `${video.height}`, playsinline: '', preload, ...attributes })
                    .style(MediaAsset.placeholderStyle(video))
                    .onMount(VideoPlayback({ source, skin: skin && model.skin === 'loading', active, presentation, motion: model.motion }))
                    .children(tracks.map((track) => h.track.attrs(track)));
            return model.status === 'error'
                ? LoadState.failure(h, { kind: 'video', name: Presentation.guards.Inline(presentation) ? presentation.label : undefined, href: source.src, extent: video, locale: h.reads.locale })
                : Presentation.match(presentation, {
                      Still: ({ alt }) => root('still').children(element({ ...Alt.match(alt, { Decorative: (): Html.Attributes => ({ 'aria-hidden': 'true' }), Described: ({ text }): Html.Attributes => ({ 'aria-label': text }) }), muted: '', poster: posterUrl })),
                      Inline: ({ label }) =>
                          skin && model.skin === 'loaded'
                              ? root('skin').children(
                                    SkinTextElement(h).children(
                                        VideoPlayerElement(h).children(
                                            VideoSkinElement(h)
                                                .style({ aspectRatio: `${video.width} / ${video.height}` })
                                                .children(element({ 'aria-label': label }), Picture.poster(h, poster, extent?.width)),
                                        ),
                                    ),
                                )
                              : root('native').children(element({ 'aria-label': label, controls: '', poster: posterUrl })),
                      Background: () =>
                          root('background').children(
                              element({ 'aria-hidden': 'true', muted: '', loop: '', preload: model.motion && extent !== undefined ? 'auto' : preload, poster: posterUrl }),
                              h.button
                                  .attrs({ type: 'button', 'aria-pressed': model.motion ? 'true' : 'false', class: 'part-motionToggle part-VideoPlayer-motionToggle' })
                                  .on('click', Message.ToggledMotion())
                                  .children(localization(h.reads.locale).motion),
                          ),
                  });
        },
    }),
    { Presentation, Source, Track },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { VideoPlayer };
