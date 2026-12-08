import { Messages } from '@rasm/web-ui/messages';
import { Array, Effect, Function, Match, Option, Order, Queue, Schema, Stream } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import { Failure } from '#/view/failure';
import { Picture } from '#/view/picture';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

const messages = Messages.make('en', { motion: 'Background motion' }, { fa: { motion: 'حرکت پس‌زمینه' }, ar: { motion: 'حركة الخلفية' } });

// --- [MODELS] --------------------------------------------------------------------------

const Playback = Schema.TaggedUnion({
    Inline: { label: Schema.NonEmptyString, controls: Schema.Literals(['native', 'branded']) },
    Ambient: {},
});

const Source = Schema.TaggedUnion({
    Progressive: { src: Schema.String },
    Hls: { src: Schema.String },
});

const Track = Schema.Struct({
    kind: Schema.Literals(['captions', 'subtitles', 'descriptions']),
    src: Schema.String,
    srclang: Schema.NonEmptyString,
    label: Schema.NonEmptyString,
});

const Tree = Schema.TaggedUnion({
    Native: { label: Schema.NonEmptyString },
    Pending: { label: Schema.NonEmptyString },
    Branded: { label: Schema.NonEmptyString },
    Ambient: {},
});

const Extent = Schema.Struct({ width: Schema.Finite, density: Schema.Finite });

const Message = UiSchema.TaggedEnum({
    Revealed: { extent: Extent },
    LoadedSkin: {},
    FailedSkin: {},
    Played: {},
    Blocked: {},
    PreferredMotion: { reduced: Schema.Boolean },
    ToggledMotion: {},
    FailedLoad: {},
    ClickedRetry: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const VideoPlayerElement = Html.customElement({ tag: 'video-player' });

const VideoSkinElement = Html.customElement({ tag: 'video-skin' });

const Playing = Mount.makeStream('VideoPlaying', { args: { source: Source, skin: Schema.Boolean, active: Schema.Boolean, playback: Playback, motion: Schema.Boolean } }, (node: HTMLVideoElement, { source, skin }, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const seen = yield* Stream.share(HtmlMount.onScreen(node, {}), { capacity: 'unbounded', replay: 1 });
            const revealed = seen.pipe(Stream.filter(Function.identity), Stream.take(1));
            const attached = Source.match(source, {
                Progressive: () => Stream.empty,
                Hls: ({ src }) =>
                    Stream.unwrap(
                        Effect.gen(function* () {
                            const errors = yield* Queue.unbounded<{ readonly fatal: boolean }>();
                            yield* node.canPlayType('application/vnd.apple.mpegurl') === ''
                                ? Effect.gen(function* () {
                                      const { default: Hls } = yield* Effect.tryPromise({ try: () => import('hls.js'), catch: MediaError.of({ _tag: 'Unavailable' }, 'hls.js') });
                                      yield* Effect.filterOrFail(Effect.sync(Hls.isSupported), Function.identity, () => MediaError.of({ _tag: 'Unsupported' }, src)());
                                      const player = yield* Effect.acquireRelease(
                                          Effect.sync(() => new Hls()),
                                          (held) => Effect.sync(() => held.destroy()),
                                      );
                                      yield* Effect.sync(() =>
                                          player.on(Hls.Events.ERROR, (_, data) => {
                                              Queue.offerUnsafe(errors, data);
                                          }),
                                      );
                                      yield* Effect.sync(() => player.loadSource(src));
                                      yield* Effect.sync(() => player.attachMedia(node));
                                  })
                                : Effect.sync(() => node.setAttribute('src', src));
                            return Stream.fromQueue(errors).pipe(
                                Stream.filter(({ fatal }) => fatal),
                                Stream.take(1),
                                Stream.as(Message.FailedLoad()),
                            );
                        }),
                    ).pipe(
                        Stream.tapError(Effect.logWarning),
                        Stream.orElseSucceed(() => Message.FailedLoad()),
                    ),
            });
            const skinned = Effect.all(
                [Effect.tryPromise({ try: () => import('@videojs/html/video/player'), catch: MediaError.of({ _tag: 'Unavailable' }, '@videojs/html/video/player') }), Effect.tryPromise({ try: () => import('@videojs/html/video/skin'), catch: MediaError.of({ _tag: 'Unavailable' }, '@videojs/html/video/skin') })],
                { concurrency: 'unbounded' },
            ).pipe(
                Effect.as(Message.LoadedSkin()),
                Effect.catch((error) => Effect.logWarning(error).pipe(Effect.as(Message.FailedSkin()))),
            );
            const hold = Effect.succeed(Component.noop);
            const pause = Effect.sync(() => node.pause()).pipe(Effect.as(Component.noop));
            const play = Effect.tryPromise({
                try: () => {
                    node.muted = true;
                    return node.play();
                },
                catch: MediaError.of({ _tag: 'Unavailable' }, node.currentSrc),
            }).pipe(
                Effect.as<typeof Message.Type | Component.Noop>(Component.noop),
                Effect.catch((error) => Effect.logInfo(error).pipe(Effect.as(Message.Blocked()))),
            );
            return Stream.mergeAll<typeof Message.Type | Component.Noop, never, never>(
                [
                    revealed.pipe(Stream.map(() => Message.Revealed({ extent: { width: node.getBoundingClientRect().width, density: devicePixelRatio } }))),
                    revealed.pipe(Stream.flatMap(() => attached)),
                    skin ? revealed.pipe(Stream.mapEffect(() => skinned)) : Stream.empty,
                    Stream.zipLatest(seen, changes).pipe(
                        Stream.mapEffect(([visible, { active, playback, motion }]) =>
                            Playback.match(playback, {
                                Inline: () => (visible && active ? hold : pause),
                                Ambient: () => (visible && active && motion ? play : pause),
                            }),
                        ),
                    ),
                    Stream.fromEventListener(node, 'playing').pipe(Stream.take(1), Stream.as(Message.Played())),
                    Stream.fromEventListener(node, 'error', { capture: true }).pipe(Stream.take(1), Stream.as(Message.FailedLoad())),
                ],
                { concurrency: 'unbounded' },
            );
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const VideoPlayer = Object.assign(
    Html.component({
        name: 'VideoPlayer',
        props: Schema.Struct({
            video: MediaAsset.cases.video,
            source: Source,
            poster: Schema.optionalKey(Picture.Still),
            playback: Playback,
            active: Schema.Boolean,
            tracks: Schema.Array(Track),
        }),
        model: Schema.Struct({
            revealed: Schema.Option(Extent),
            skin: Schema.Literals(['pending', 'loaded', 'declined']),
            played: Schema.Boolean,
            motion: Schema.Boolean,
            attempt: Schema.Int,
            failed: Schema.Boolean,
        }),
        message: Message,
        reads: { locale: { provider: Messages.Locale, optional: true } },
    }).make({
        init: () => ({ revealed: Option.none(), skin: 'pending' as const, played: false, motion: false, attempt: 0, failed: false }),
        update: {
            Revealed: ($, { extent }) => $.evolve({ revealed: Option.some(extent) }),
            LoadedSkin: ($) => $.evolve({ skin: $.model.played ? 'declined' : 'loaded' }),
            FailedSkin: ($) => $.evolve({ skin: 'declined' }),
            Played: ($) => $.evolve({ played: true }),
            Blocked: ($) => $.evolve({ motion: false }),
            PreferredMotion: ($, { reduced }) => $.evolve({ motion: !reduced }),
            ToggledMotion: ($) => $.evolve({ motion: !$.model.motion }),
            FailedLoad: ($) => $.evolve({ failed: true }),
            ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1, failed: false, played: false }),
        },
        subscriptions: ({ props }) => [Playback.guards.Ambient(props.playback) && HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.PreferredMotion({ reduced }))],
        view: (h, model) => {
            const { video, source, poster, playback, active, tracks } = h.props;
            const tree = Playback.match(playback, {
                Inline: ({ label, controls }) =>
                    Match.value({ controls, skin: model.skin }).pipe(
                        Match.when({ controls: 'branded', skin: 'loaded' }, () => Tree.cases.Branded.make({ label })),
                        Match.when({ controls: 'branded', skin: 'pending' }, () => Tree.cases.Pending.make({ label })),
                        Match.orElse(() => Tree.cases.Native.make({ label })),
                    ),
                Ambient: () => Tree.cases.Ambient.make({}),
            });
            const shown = Option.all({ extent: model.revealed, still: Option.fromUndefinedOr(poster) });
            const still = shown.pipe(
                Option.map(({ extent: { width, density }, still: { image, src, sources } }) => {
                    const ladder = Array.sort(
                        Array.append(
                            Array.filter(sources, ({ mime }) => mime === image.mime),
                            { width: image.width, mime: image.mime, src },
                        ),
                        Order.mapInput(Order.Number, ({ width: rung }: { readonly width: number }) => rung),
                    );
                    return Option.getOrElse(
                        Array.findFirst(ladder, (rung) => rung.width >= width * density),
                        () => Array.lastNonEmpty(ladder),
                    ).src;
                }),
                Option.getOrUndefined,
            );
            const preload = (ready: 'auto' | 'metadata') => (Option.isSome(model.revealed) ? ready : 'none');
            const element = (attributes: Html.Attributes) =>
                h.video
                    .key(`${source.src}:${model.attempt}`)
                    .attrs({ width: `${video.width}`, height: `${video.height}`, playsinline: '', ...attributes })
                    .style({ '--media-color': video.color, '--media-placeholder': video.placeholder === undefined ? undefined : `url("${video.placeholder.dataUrl()}")` })
                    .onMount(Playing({ source, skin: Tree.guards.Pending(tree), active, playback, motion: model.motion }))
                    .children(
                        ...Source.match(source, {
                            Progressive: ({ src }) => [h.source.attrs({ src, type: video.codecs.length === 0 ? video.mime : `${video.mime}; codecs="${video.codecs.join(', ')}"` })],
                            Hls: () => [],
                        }),
                        ...tracks.map(({ kind, src, srclang, label }) => h.track.attrs({ kind, src, srclang, label })),
                    );
            const native = ({ label }: { readonly label: string }) => h.div.attr('data-video-player', 'native').children(element({ 'aria-label': label, controls: '', preload: preload('metadata'), poster: still }));
            return model.failed
                ? Failure(h, { kind: 'video', href: source.src, extent: video, locale: h.reads.locale, retry: Message.ClickedRetry() })
                : Tree.match(tree, {
                      Native: native,
                      Pending: native,
                      Branded: ({ label }) =>
                          h.div.attr('data-video-player', 'branded').children(
                              VideoPlayerElement(h).children(
                                  VideoSkinElement(h)
                                      .style({ aspectRatio: `${video.width} / ${video.height}` })
                                      .children(
                                          element({ 'aria-label': label, preload: preload('metadata') }),
                                          ...Option.match(shown, {
                                              onNone: () => [],
                                              onSome: ({ extent, still: framed }) => [h.div.attr('slot', 'poster').children(Picture(h, { key: 'poster', props: { ...framed, sizes: `${Math.ceil(extent.width)}px`, priority: 'visible' } }))],
                                          }),
                                      ),
                              ),
                          ),
                      Ambient: () =>
                          h.div.attr('data-video-player', 'ambient').children(
                              element({ 'aria-hidden': 'true', muted: '', loop: '', preload: preload(model.motion ? 'auto' : 'metadata'), poster: still }),
                              h.button
                                  .attrs({ type: 'button', 'aria-pressed': model.motion ? 'true' : 'false', 'data-video-motion': '' })
                                  .on('click', Message.ToggledMotion())
                                  .children(messages(h.reads.locale ?? undetermined).motion),
                          ),
                  });
        },
    }),
    { Playback, Source, Track },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { VideoPlayer };
