import { Messages } from '@rasm/web-ui/messages';
import { Array, Duration, Function, Number, Option, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { Failure } from '#/view/failure';

// --- [CONSTANTS] -----------------------------------------------------------------------

const loudest = 2 ** (8 * Uint8Array.BYTES_PER_ELEMENT) - 1;

// --- [MODELS] --------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({
    Revealed: {},
    Progressed: { time: Schema.Finite },
    FailedLoad: {},
    ClickedRetry: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const outline = (levels: readonly number[]) =>
    Option.map(Option.liftPredicate(levels, Array.isReadonlyArrayNonEmpty), (present) => {
        const edge = (sign: 1 | -1) => present.map((level, index) => `${index + 0.5} ${(loudest - sign * level) / 2}`);
        return `M${[...edge(1), ...edge(-1).toReversed()].join('L')}Z`;
    });

const Listening = Mount.makeStream('AudioListening', {}, (node: HTMLAudioElement) =>
    Stream.mergeAll<typeof Message.Type, never, never>(
        [
            HtmlMount.onScreen(node, {}).pipe(Stream.filter(Function.identity), Stream.take(1), Stream.as(Message.Revealed())),
            Stream.fromEventListener(node, 'timeupdate').pipe(Stream.map(() => Message.Progressed({ time: node.currentTime }))),
            Stream.fromEventListener(node, 'error', { capture: true }).pipe(Stream.take(1), Stream.as(Message.FailedLoad())),
        ],
        { concurrency: 'unbounded' },
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const AudioPlayer = Html.component({
    name: 'AudioPlayer',
    props: Schema.Struct({ audio: MediaAsset.cases.audio, src: Schema.String, label: Schema.NonEmptyString }),
    model: Schema.Struct({ revealed: Schema.Boolean, time: Schema.Finite, attempt: Schema.Int, failed: Schema.Boolean }),
    message: Message,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => ({ revealed: false, time: 0, attempt: 0, failed: false }),
    update: {
        Revealed: ($) => $.evolve({ revealed: true }),
        Progressed: ($, { time }) => $.evolve({ time }),
        FailedLoad: ($) => $.evolve({ failed: true }),
        ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1, failed: false, time: 0 }),
    },
    view: (h, model) => {
        const { audio, src, label } = h.props;
        const levels = Array.fromIterable(audio.peaks);
        const played = Math.round(Number.clamp(model.time / Duration.toSeconds(audio.duration), { minimum: 0, maximum: 1 }) * levels.length);
        return model.failed
            ? Failure(h, { kind: 'audio', href: src, extent: undefined, locale: h.reads.locale, retry: Message.ClickedRetry() })
            : h.div.attr('data-audio-player', '').children(
                  outline(levels).pipe(
                      Option.map((peaks) =>
                          h.svg.attrs({ viewBox: `0 0 ${levels.length} ${loudest}`, preserveAspectRatio: 'none', 'aria-hidden': 'true', 'data-audio-waveform': '' }).children(
                              h.path.attrs({ d: peaks, 'data-audio-peaks': '' }),
                              outline(Array.take(levels, played)).pipe(
                                  Option.map((d) => h.path.attrs({ d, 'data-audio-played': '' })),
                                  Option.getOrUndefined,
                              ),
                          ),
                      ),
                      Option.getOrUndefined,
                  ),
                  h.audio
                      .key(`${src}:${model.attempt}`)
                      .attrs({ controls: '', preload: model.revealed ? 'metadata' : 'none', 'aria-label': label })
                      .onMount(Listening())
                      .children(h.source.attrs({ src, type: audio.codecs.length === 0 ? audio.mime : `${audio.mime}; codecs="${audio.codecs.join(', ')}"` })),
              );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AudioPlayer };
