import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Duration, Effect, Function, Number, Option, Schema, Stream, Struct } from 'effect';
import { Command, Component, Mount, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { DirectionProvider, Slider } from 'effect/ui/kit';
import { MediaAsset } from '#/asset';
import { LoadState } from '#/view/load-state';
import { Playback } from '#/view/playback';

// --- [VALUES] --------------------------------------------------------------------------

const maximumLevel = 2 ** (8 * Uint8Array.BYTES_PER_ELEMENT) - 1;

const Track = Html.ref('AudioTrack', 'audio');

const formatDuration = (seconds: number, format: Format) => format.duration(Duration.seconds(Math.trunc(seconds)), { style: 'long', fractionalDigits: 0 });

const localization = translate(
    'en',
    { position: 'Playback position', progress: ({ time, total }: { readonly time: number; readonly total: number }, format: Format) => `${formatDuration(time, format)} of ${formatDuration(total, format)}` },
    { fa: { position: 'موقعیت پخش', progress: ({ time, total }, format) => `${formatDuration(time, format)} از ${formatDuration(total, format)}` }, ar: { position: 'موضع التشغيل', progress: ({ time, total }, format) => `${formatDuration(time, format)} من ${formatDuration(total, format)}` } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ ...LoadState.cases, Revealed: {}, Heard: { event: Playback }, Progressed: { time: Schema.Finite }, Dragged: { time: Schema.Finite }, Released: { time: Schema.Finite }, EndedDrag: {}, Arrived: { time: Schema.Finite } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const outline = Function.memoize((peaks: Uint8Array) => {
    const edge = (sign: 1 | -1) => Array.fromIterable(peaks).map((level, index) => `${index + 0.5} ${(maximumLevel - sign * level) / 2}`);
    return `M${[...edge(1), ...edge(-1).toReversed()].join('L')}Z`;
});

const awaitSeeked = (track: HTMLAudioElement) =>
    Effect.callback<void>((resume, signal) => {
        track.addEventListener('seeked', () => (track.seeking ? undefined : resume(Effect.void)), { signal });
    });

const Seek = Command.make('AudioSeek', { args: { time: Schema.Finite }, mode: 'switch' }, ({ time }) =>
    Renderer.Refs.use((refs) => refs.lookup(Track)).pipe(
        Effect.flatMap(Effect.fromOption),
        Effect.flatMap((track) => Playback.seek(track, track.currentSrc, time).pipe(Effect.andThen(awaitSeeked(track)))),
        Effect.as(Message.Arrived({ time })),
        Effect.orElseSucceed(() => Component.noop),
    ),
);

const WaveformDrag = Mount.makeStream('WaveformDrag', { args: { isDragging: Schema.Boolean } }, (_node: HTMLElement, _args, changes) =>
    changes.pipe(
        Stream.filter(({ isDragging }) => !isDragging),
        Stream.as(Message.EndedDrag()),
    ),
);

const AudioPlayback = Mount.makeStream('AudioPlayback', { args: { active: Schema.Boolean } }, (node: HTMLAudioElement, _args, changes) =>
    Stream.mergeAll<typeof Message.Type | Component.Noop, never, never>(
        [
            HtmlMount.onScreen(node, {}).pipe(Stream.filter(Function.identity), Stream.take(1), Stream.as(Message.Revealed())),
            Stream.sync(() => Message.Progressed({ time: node.currentTime })),
            Stream.map(Playback.stream(node), (event) => Message.Heard({ event })),
            changes.pipe(
                Stream.filter(({ active }) => !active),
                Stream.tap(() => Effect.sync(() => node.pause())),
                Stream.as(Component.noop),
            ),
            Stream.fromEventListener(node, 'error', { capture: true }).pipe(Stream.take(1), Stream.as(Message.FailedLoad())),
        ],
        { concurrency: 'unbounded' },
    ),
);

const AudioPlayer = Html.component({
    name: 'AudioPlayer',
    props: Schema.Struct({ id: Schema.optionalKey(Schema.NonEmptyString), audio: Schema.Struct(Struct.pick(MediaAsset.cases.audio.fields, ['duration', 'peaks'])), src: Schema.String, label: Schema.NonEmptyString, active: Schema.optionalKey(Schema.Boolean) }),
    model: Schema.Struct({ ...LoadState.fields, revealed: Schema.Boolean, time: Schema.Finite, requested: Schema.Option(Schema.Struct({ time: Schema.Finite, isReleased: Schema.Boolean })) }),
    message: Message,
    events: Playback,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => ({ ...LoadState.initial, revealed: false, time: 0, requested: Option.none() }),
    onPropsChange: LoadState.reload(Struct.get('src')),
    update: ($, message) =>
        Message.matchOrElse(
            message,
            {
                Revealed: () => $.evolve({ revealed: true }),
                Heard: ({ event }) => $.evolve(Playback.guards.Progressed(event) ? { time: event.time } : {}).emit(event),
                Progressed: ({ time }) => $.evolve({ time }),
                Dragged: ({ time }) => $.evolve({ requested: Option.some({ time, isReleased: false }) }),
                Released: ({ time }) => $.evolve({ requested: Option.some({ time, isReleased: true }) }).run(Seek.make({ time })),
                EndedDrag: () => $.evolve({ requested: Option.filter(({ isReleased }) => isReleased) }),
                Arrived: ({ time }) => (Option.exists($.model.requested, (request) => request.isReleased && request.time === time) ? $.evolve({ time, requested: Option.none() }) : $.model),
            },
            (loading) => $.evolve({ ...LoadState.next($.model, loading), ...(Message.guards.Reloaded(loading) && { requested: Option.none() }) }),
        ),
    view: (h, model) => {
        const { id, audio, src, label, active = true } = h.props;
        const text = localization(h.reads.locale);
        const total = Duration.toSeconds(audio.duration);
        const time = Number.clamp(Option.match(model.requested, { onNone: () => model.time, onSome: Struct.get('time') }), { minimum: 0, maximum: total });
        const step = Number.min(1, total / 100);
        const waveform = () =>
            Slider(h, {
                key: 'position',
                props: { value: time, max: total, step, largeStep: step * 10 },
                onEmit: { Moved: ({ value }) => (typeof value === 'number' ? Message.Dragged({ time: value }) : undefined), Committed: ({ value }) => (typeof value === 'number' ? Message.Released({ time: value }) : undefined) },
                view: (slider) =>
                    slider
                        .root(h.div.attrs({ dir: 'ltr', class: 'part-waveform part-AudioPlayer-waveform' }))
                        .onMount(WaveformDrag({ isDragging: slider.dragging }))
                        .children(
                            slider
                                .control(slider.track(h.div))
                                .children(
                                    h.svg.attrs({ viewBox: `0 0 ${audio.peaks.length} ${maximumLevel}`, preserveAspectRatio: 'none', 'aria-hidden': 'true' }).children(h.path.attrs({ d: outline(audio.peaks), 'data-audio-peaks': '' }), slider.indicator(h.path.attrs({ d: outline(audio.peaks), 'data-audio-played': '' }))),
                                    slider.thumb({ element: h.div.class('part-playhead', 'part-AudioPlayer-playhead'), input: h.input.attrs({ 'aria-label': text.position, 'aria-valuetext': text.progress({ time, total }) }) }),
                                ),
                        ),
            });
        return model.status === 'error'
            ? LoadState.failure(h, { kind: 'audio', name: label, href: src, extent: undefined, locale: h.reads.locale })
            : h.div.class('part-root', 'part-AudioPlayer-root').children(
                  audio.peaks.length > 0 ? DirectionProvider(h, { key: 'timeline', props: { direction: 'ltr' }, view: waveform }) : undefined,
                  h.audio
                      .key(`${model.attempt}`)
                      .ref(Track)
                      .attrs({ id, src, controls: '', preload: model.revealed ? 'metadata' : 'none', 'aria-label': label })
                      .onMount(AudioPlayback({ active })),
              );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AudioPlayer };
