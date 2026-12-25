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

const isAudible = (target: EventTarget | null) => target instanceof HTMLMediaElement && !target.paused && !target.muted && target.volume > 0;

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
                node.ownerDocument.addEventListener(type, ({ target }) => (target !== node && isAudible(target) && isAudible(node) ? node.pause() : undefined), { capture: true, signal });
            });
        }),
    );

const controlPlayer = (player: string, run: (node: HTMLMediaElement) => Effect.Effect<unknown, WebMediaError>) =>
    Effect.suspend(() => Effect.fromOption(Option.liftPredicate(document.getElementById(player), (node) => node instanceof HTMLMediaElement))).pipe(
        Effect.mapError(WebMediaError.from({ _tag: 'Unavailable' }, player)),
        Effect.flatMap(run),
        Effect.as(true),
        Effect.catch((error) => error.pipe(Cause.fail, Effect.logInfo, Effect.as(false))),
    );

const isInterrupted = ({ cause }: WebMediaError) => cause instanceof DOMException && cause.name === 'AbortError';

const awaitMetadata = (node: HTMLMediaElement, player: string) =>
    Effect.callback<void, WebMediaError>((resume, signal) => {
        node.addEventListener('loadedmetadata', () => resume(Effect.void), { signal });
        node.addEventListener('error', () => resume(Effect.fail(WebMediaError.of({ _tag: 'Unreadable' }, player))), { signal });
    });

const seek = (node: HTMLMediaElement, player: string, time: number) =>
    Effect.suspend(() => {
        const move = Effect.sync(() => Object.assign(node, { currentTime: time }));
        return node.readyState === node.HAVE_NOTHING ? Effect.all([move, awaitMetadata(node, player), move], { discard: true }) : Effect.asVoid(move);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Playback = Object.assign(Event, {
    stream,
    seek,
    Play: Command.make('MediaPlay', { args: { player: Schema.NonEmptyString } }, ({ player }) => controlPlayer(player, (node) => Effect.tryPromise({ try: () => node.play(), catch: WebMediaError.from({ _tag: 'Unavailable' }, player) }).pipe(Effect.catchIf(isInterrupted, () => Effect.void)))),
    Pause: Command.make('MediaPause', { args: { player: Schema.NonEmptyString } }, ({ player }) => controlPlayer(player, (node) => Effect.sync(() => node.pause()))),
    Seek: Command.make('MediaSeek', { args: { player: Schema.NonEmptyString, time: Schema.Finite }, mode: 'switch', group: ['player'] }, ({ player, time }) => controlPlayer(player, (node) => seek(node, player, time))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Playback };
