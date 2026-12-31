import { assert, expect, it } from '@effect/vitest';
import { Locale } from '@rasm/intl/locale';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MediaAsset } from '@rasm/web-media/asset';
import { ingestFile } from '@rasm/web-media/ingest/file';
import { Ladder } from '@rasm/web-media/ladder';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { Playback } from '@rasm/web-media/view/playback';
import { VideoPlayer } from '@rasm/web-media/view/video-player';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { Localized } from '@rasm/web-ui/localized';
import { Array, Duration, Effect, Fiber, Option, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { Mp3OutputFormat, Mp4OutputFormat, WavOutputFormat, WebMOutputFormat } from 'mediabunny';
import { page, userEvent } from 'vitest/browser';
import { sampleMedia } from '#/sample-media.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pressed: { player: Schema.String, time: Schema.Finite }, Heard: { player: Schema.String, event: Playback } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const awaitEvent = (player: HTMLMediaElement, type: 'ended' | 'play' | 'timeupdate') =>
    Effect.callback<void>((resume, signal) => {
        player.addEventListener(type, () => resume(Effect.void), { signal });
    });

const element = (container: Element, selector: string) => Effect.fromNullishOr(container.querySelector<HTMLVideoElement>(selector));

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 32, maximum: 32 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }), peakCount: 8 } as const;

const recorded = Effect.fnUntraced(function* (format: Parameters<typeof sampleMedia>[0]) {
    const file = yield* sampleMedia(format);
    const src = yield* Effect.acquireRelease(
        Effect.sync(() => URL.createObjectURL(file)),
        (url) => Effect.sync(() => URL.revokeObjectURL(url)),
    );
    const asset = yield* Effect.flatMap(ingestFile(file, options), ({ asset: described }) => Effect.fromOption(Option.liftPredicate(described, MediaAsset.isAnyOf(['audio', 'video']))));
    return { asset, file, src };
});

const Background = Html.component({ name: 'Background', props: Schema.Struct({ policy: Schema.Literals(['system', 'reduced']), video: MediaAsset.cases.video, src: Schema.String }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { policy, video, src } = h.props;
        return MotionPolicy(h, { props: { policy }, view: ({ region }) => region(h.div).children(VideoPlayer(h, { props: { video, source: VideoPlayer.Source.cases.Progressive.make({ src }), presentation: VideoPlayer.Presentation.cases.Background.make({}), active: true, tracks: [] } })) });
    },
});

const Cinema = Html.component({ name: 'Cinema', props: Schema.Struct({ video: MediaAsset.cases.video, src: Schema.String }), model: Schema.Struct({ heard: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ heard: [] }),
    update: {
        Pressed: ($, { player, time }) => $.evolve({}).run(Playback.Seek.make({ player, time }).pipe(Command.asNoop), Playback.Play.make({ player }).pipe(Command.asNoop)),
        Heard: ($, { player, event }) => (Playback.guards.Progressed(event) ? $.model : $.evolve({ heard: Array.append(`${player} ${event._tag}`) })),
    },
    view: (h, { heard }) =>
        h.div.children(
            ['film', 'interview'].map((player) =>
                h.section
                    .key(player)
                    .children(
                        VideoPlayer(h, {
                            key: player,
                            props: { id: player, video: h.props.video, source: VideoPlayer.Source.cases.Progressive.make({ src: h.props.src }), presentation: VideoPlayer.Presentation.cases.Inline.make({ label: player, controls: 'native' }), active: true, tracks: [] },
                            onEmit: (event) => Message.Heard({ player, event }),
                        }),
                        h.button.on('click', Message.Pressed({ player, time: 0.5 })).children(`Play the second half of the ${player}`),
                    ),
            ),
            h.output(heard.join(', ')),
        ),
});

const Skinned = Html.component({ name: 'Skinned', props: Schema.Struct({ video: MediaAsset.cases.video, src: Schema.String, locale: Locale }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { video, src, locale } = h.props;
        return Localized(h, {
            props: { locale },
            view: ({ lang, dir }) => h.div.attrs({ lang, dir }).children(VideoPlayer(h, { key: 'film', props: { video, source: VideoPlayer.Source.cases.Progressive.make({ src }), presentation: VideoPlayer.Presentation.cases.Inline.make({ label: 'Walk', controls: 'skin' }), active: true, tracks: [] } })),
        });
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([new WavOutputFormat(), new Mp3OutputFormat(), new Mp4OutputFormat(), new WebMOutputFormat()])(
    'plays $mimeType to its end, as long as it was measured',
    Effect.fnUntraced(function* (format) {
        const container = yield* attachElement('main');
        const { asset, file, src } = yield* recorded(format);
        yield* MediaAsset.guards.audio(asset)
            ? BrowserHost.mountEffect(AudioPlayer, { audio: asset, src, label: file.name }, container, { head: false })
            : BrowserHost.mountEffect(VideoPlayer, { video: asset, source: VideoPlayer.Source.cases.Progressive.make({ src }), presentation: VideoPlayer.Presentation.cases.Inline.make({ label: file.name, controls: 'native' }), active: true, tracks: [] }, container, { head: false });
        const player = yield* Effect.fromNullishOr(container.querySelector<HTMLMediaElement>('audio, video'));
        player.muted = true;
        yield* Effect.promise(() => userEvent.tab());
        const ended = yield* Effect.forkScoped(awaitEvent(player, 'ended'), { startImmediately: true });
        yield* Effect.promise(() => player.play());
        yield* Fiber.join(ended);

        assert.strictEqual(container.textContent, '');
        assert.approximately(player.currentTime, Duration.toSeconds(asset.duration), 0.1);
    }),
);

it.live.each([
    { muted: false, playing: [false, true] },
    { muted: true, playing: [true, true] },
])(
    'rests a film as another one starts to sound, even in the moment of its own start, unless it was muted: $muted',
    Effect.fnUntraced(function* ({ muted, playing }) {
        const container = yield* attachElement('main');
        container.style.inlineSize = '200px';
        const { asset, src } = yield* recorded(new WebMOutputFormat());
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        yield* BrowserHost.mountEffect(Cinema, { video, src }, container, { head: false });
        const [film, interview] = yield* Effect.all([element(container, '#film'), element(container, '#interview')]);
        [film, interview].forEach((player) => {
            player.toggleAttribute('loop', true);
        });
        film.muted = muted;
        const sounding = yield* awaitEvent(film, 'play').pipe(Effect.andThen(Effect.promise(() => interview.play())), Effect.forkScoped({ startImmediately: true }));
        yield* Effect.promise(() => page.getByRole('button', { name: 'Play the second half of the film' }).click());
        yield* Fiber.join(sounding);

        yield* Effect.promise(() => expect.poll(() => [!film.paused, !interview.paused]).toStrictEqual(playing));
    }),
);

it.live(
    'lets the later of two films sound that start in one moment',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        container.style.inlineSize = '200px';
        const { asset, src } = yield* recorded(new WebMOutputFormat());
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        yield* BrowserHost.mountEffect(Cinema, { video, src }, container, { head: false });
        const [film, interview] = yield* Effect.all([element(container, '#film'), element(container, '#interview')]);
        [film, interview].forEach((player) => {
            player.toggleAttribute('loop', true);
        });
        yield* Effect.forEach([film, interview], (player) => Effect.exit(Effect.promise(() => player.play())), { concurrency: 'unbounded' });

        yield* Effect.promise(() => expect.poll(() => [!film.paused, !interview.paused]).toStrictEqual([false, true]));
    }),
);

it.live(
    'keeps a film at rest that its browser sets going again as another one starts, and plays it for a later press',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        container.style.inlineSize = '200px';
        const { asset, src } = yield* recorded(new WebMOutputFormat());
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        yield* BrowserHost.mountEffect(Cinema, { video, src }, container, { head: false });
        const [film, interview] = yield* Effect.all([element(container, '#film'), element(container, '#interview')]);
        const play = (player: HTMLVideoElement) => Effect.exit(Effect.promise(() => player.play()));
        const isPlaying = (playing: readonly boolean[]) => Effect.promise(() => expect.poll(() => [!film.paused, !interview.paused]).toStrictEqual(playing));
        [film, interview].forEach((player) => {
            player.toggleAttribute('loop', true);
        });
        yield* play(film);
        const echoed = yield* awaitEvent(interview, 'play').pipe(Effect.andThen(play(film)), Effect.forkScoped({ startImmediately: true }));
        yield* play(interview);
        yield* Fiber.join(echoed);
        yield* isPlaying([false, true]);
        yield* awaitEvent(interview, 'timeupdate');
        yield* isPlaying([false, true]);
        yield* play(film);
        yield* isPlaying([true, false]);
    }),
);

it.live(
    'plays a film from the place a page asks for and tells the page how it went',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        container.style.inlineSize = '200px';
        const { asset, src } = yield* recorded(new WebMOutputFormat());
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        yield* BrowserHost.mountEffect(Cinema, { video, src }, container, { head: false });
        yield* Effect.promise(() => page.getByRole('button', { name: 'Play the second half of the film' }).click());
        yield* Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent('film Played, film Paused, film Ended'));
    }),
);

it.live(
    'starts at the place a page asked for before the film had a file, though the browser forgot it',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        container.style.inlineSize = '200px';
        const { asset, src } = yield* recorded(new WebMOutputFormat());
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        yield* BrowserHost.mountEffect(Cinema, { video, src }, container, { head: false });
        const film = yield* element(container, '#film');
        film.toggleAttribute('autoplay', true);
        film.muted = true;
        film.removeAttribute('src');
        film.load();
        yield* Effect.promise(() => page.getByRole('button', { name: 'Play the second half of the film' }).click());
        yield* Effect.promise(() => expect.poll(() => film.currentTime, { timeout: 20_000 }).toBe(0.5));
        const started = yield* Effect.callback<number>((resume, signal) => {
            film.addEventListener('timeupdate', () => (film.paused || film.seeking || film.readyState < film.HAVE_FUTURE_DATA ? undefined : resume(Effect.sync(() => film.currentTime))), { signal });
            film.currentTime = 0;
            film.src = src;
        });

        assert.isAtLeast(started, 0.5);
    }),
);

it.live.each([
    { policy: 'system', pressed: 'true', played: 1 },
    { policy: 'reduced', pressed: 'false', played: 0 },
] as const)(
    'moves a background by itself where the page allows it, $policy, and always once a person asks',
    Effect.fnUntraced(function* ({ policy, pressed, played }) {
        const container = yield* attachElement('main');
        const { asset, src } = yield* recorded(new WebMOutputFormat());
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        yield* BrowserHost.mountEffect(Background, { policy, video, src }, container, { head: false });
        const toggle = page.getByRole('button', { name: 'Background motion' });
        const player = yield* element(container, 'video');
        yield* Effect.promise(() => expect.poll(() => [player.preload === 'none', toggle.element().getAttribute('aria-pressed'), player.played.length], { timeout: 20_000 }).toStrictEqual([false, pressed, played]));
        yield* Effect.when(
            Effect.promise(() => toggle.click()),
            Effect.succeed(played === 0),
        );
        yield* Effect.promise(() => expect.poll(() => player.played.length, { timeout: 20_000 }).toBe(1));
    }),
);

it.live(
    'names the controls of its skin in the language of the page',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        const { asset, src } = yield* recorded(new WebMOutputFormat());
        const video = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.video));
        yield* BrowserHost.mountEffect(Skinned, { video, src, locale: new Intl.Locale('fa') }, container, { head: false });
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'پخش', exact: true })).toBeInTheDocument());
    }),
);
