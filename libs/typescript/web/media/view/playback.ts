import { Cause, Effect, MutableRef, Queue, Schema, Stream, Struct } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { WebMediaError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const restedBy = new WeakMap<EventTarget, HTMLMediaElement>();

// --- [TYPES] ---------------------------------------------------------------------------

const Event = UiSchema.TaggedEnum({ Played: {}, Paused: { time: Schema.Finite }, Ended: {}, Progressed: { time: Schema.Finite }, ChangedVolume: { volume: Schema.Finite, muted: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAudible = (target: EventTarget | null): target is HTMLMediaElement => target instanceof HTMLMediaElement && !target.paused && !target.muted && target.volume > 0;

const reports = { ended: () => Event.Ended(), pause: ({ currentTime }) => Event.Paused({ time: currentTime }), play: () => Event.Played(), timeupdate: ({ currentTime }) => Event.Progressed({ time: currentTime }), volumechange: ({ volume, muted }) => Event.ChangedVolume({ volume, muted }) } satisfies Partial<
    Record<keyof HTMLMediaElementEventMap, (player: HTMLMediaElement) => typeof Event.Type>
>;

const stream = (node: HTMLMediaElement) =>
    Stream.callback<typeof Event.Type>((queue) =>
        Effect.map(Effect.abortSignal, (signal) => {
            const isStartHeard = MutableRef.make(!node.paused);
            Struct.keys(reports).forEach((type) => {
                node.addEventListener(
                    type,
                    () => {
                        const event = reports[type](node);
                        Event.matchOrElse(event, { Played: () => MutableRef.set(isStartHeard, true), Paused: () => MutableRef.set(isStartHeard, false) }, () => undefined);
                        Queue.offerUnsafe(queue, event);
                    },
                    { signal },
                );
            });
            const rest = (other: HTMLMediaElement) => {
                restedBy.set(node, other);
                node.pause();
            };
            const yieldTo = (target: EventTarget | null) => (target !== node && isAudible(target) && !restedBy.has(target) && isAudible(node) && MutableRef.get(isStartHeard) ? rest(target) : undefined);
            const listen = (type: keyof HTMLMediaElementEventMap, listener: (target: EventTarget | null) => void) => {
                node.ownerDocument.addEventListener(type, ({ target }) => listener(target), { capture: true, signal });
            };
            listen('volumechange', yieldTo);
            listen('play', (target) => (target === node && restedBy.has(node) ? node.pause() : yieldTo(target)));
            (['timeupdate', 'pause', 'ended'] as const).forEach((type) => {
                listen(type, (target) => {
                    (restedBy.get(node) === target ? restedBy : undefined)?.delete(node);
                });
            });
        }),
    );

const controlPlayer = (player: string, run: (node: HTMLMediaElement) => Effect.Effect<unknown, WebMediaError>) =>
    Effect.sync(() => document.getElementById(player)).pipe(
        Effect.filterOrFail(
            (node) => node instanceof HTMLMediaElement,
            () => WebMediaError.of({ _tag: 'Unavailable' }, player),
        ),
        Effect.flatMap(run),
        Effect.as(true),
        Effect.catch((error) => error.pipe(Cause.fail, Effect.logInfo, Effect.as(false))),
    );

const isInterrupted = ({ cause }: WebMediaError) => cause instanceof DOMException && cause.name === 'AbortError';

const seek = Effect.fnUntraced(function* (node: HTMLMediaElement, player: string, time: number) {
    const signal = yield* Effect.abortSignal;
    const waitFor = (event: 'loadedmetadata' | 'seeked', ready: () => boolean) =>
        Effect.callback<void, WebMediaError>((resume) => {
            node.addEventListener(event, () => (ready() ? resume(Effect.void) : undefined), { signal });
            node.addEventListener('error', () => resume(WebMediaError.of({ _tag: 'Unreadable' }, player)), { signal });
        });
    const move = Effect.sync(() => Object.assign(node, { currentTime: time }));
    const hasMetadata = () => node.readyState !== node.HAVE_NOTHING;
    yield* hasMetadata() ? move : Effect.all([move, waitFor('loadedmetadata', hasMetadata), move], { discard: true });
    yield* node.seeking ? waitFor('seeked', () => !node.seeking) : Effect.void;
}, Effect.scoped);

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
