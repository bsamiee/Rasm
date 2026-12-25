import { Cause, Effect, Option, Queue, Schema, Stream, Struct } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { WebMediaError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

const Event = UiSchema.TaggedEnum({ Played: {}, Paused: { time: Schema.Finite }, Ended: {}, Progressed: { time: Schema.Finite }, ChangedVolume: { volume: Schema.Finite, muted: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const reports: Readonly<Record<'ended' | 'pause' | 'play' | 'timeupdate' | 'volumechange', (player: HTMLMediaElement) => typeof Event.Type>> = {
    ended: () => Event.Ended(),
    pause: ({ currentTime }) => Event.Paused({ time: currentTime }),
    play: () => Event.Played(),
    timeupdate: ({ currentTime }) => Event.Progressed({ time: currentTime }),
    volumechange: ({ volume, muted }) => Event.ChangedVolume({ volume, muted }),
};

const sounds = (target: EventTarget | null) => target instanceof HTMLMediaElement && !target.paused && !target.muted && target.volume > 0;

const stream = (node: HTMLMediaElement) =>
    Stream.callback<typeof Event.Type>((queue) =>
        Effect.map(Effect.abortSignal, (signal) => {
            Struct.keys(reports).forEach((type) => {
                node.addEventListener(
                    type,
                    () => {
                        Queue.offerUnsafe(queue, reports[type](node));
                    },
                    { signal },
                );
            });
            ['play', 'volumechange'].forEach((type) => {
                node.ownerDocument.addEventListener(type, ({ target }) => (target !== node && sounds(target) && sounds(node) ? node.pause() : undefined), { capture: true, signal });
            });
        }),
    );

const order = (player: string, run: (node: HTMLMediaElement) => Effect.Effect<unknown, WebMediaError>) =>
    Effect.suspend(() => Effect.fromOption(Option.liftPredicate(document.getElementById(player), (node) => node instanceof HTMLMediaElement))).pipe(
        Effect.mapError(WebMediaError.from({ _tag: 'Unavailable' }, player)),
        Effect.flatMap(run),
        Effect.as(true),
        Effect.catch((error) => error.pipe(Cause.fail, Effect.logInfo, Effect.as(false))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Playback = Object.assign(Event, {
    stream,
    Play: Command.make('MediaPlay', { args: { player: Schema.NonEmptyString } }, ({ player }) => order(player, (node) => Effect.tryPromise({ try: () => node.play(), catch: WebMediaError.from({ _tag: 'Unavailable' }, player) }))),
    Pause: Command.make('MediaPause', { args: { player: Schema.NonEmptyString } }, ({ player }) => order(player, (node) => Effect.sync(() => node.pause()))),
    Seek: Command.make('MediaSeek', { args: { player: Schema.NonEmptyString, time: Schema.Finite } }, ({ player, time }) => order(player, (node) => Effect.sync(() => Object.assign(node, { currentTime: time })))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Playback };
