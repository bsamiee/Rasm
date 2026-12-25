import { Array, Cache, Context, type Duration, Effect, Layer, MutableRef, Number, Predicate, RcRef } from 'effect';
import { HttpClient } from 'effect/http';
import { WebInteractionError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

class SoundPlayer extends Context.Service<SoundPlayer>()('@rasm/web-interaction/feedback/sound-player/SoundPlayer', {
    make: Effect.fnUntraced(function* ({ voices = 8, cached = 32, idle = '10 seconds', late = '1 second' }: { readonly voices?: number; readonly cached?: number; readonly idle?: Duration.Input; readonly late?: Duration.Input } = {}) {
        const client = HttpClient.filterStatusOk(yield* HttpClient.HttpClient);
        const contexts = yield* RcRef.make({
            acquire: Effect.acquireRelease(
                Effect.sync(() => new AudioContext({ latencyHint: 'interactive' })),
                (context) => Effect.promise(() => context.close()),
            ),
            idleTimeToLive: idle,
        });
        const files = yield* Cache.make({
            capacity: cached,
            lookup: Effect.fnUntraced(function* (url: string) {
                const bytes = yield* Effect.flatMap(client.get(url), ({ arrayBuffer }) => arrayBuffer);
                const context = yield* RcRef.get(contexts);
                return yield* Effect.tryPromise({ try: () => context.decodeAudioData(bytes), catch: WebInteractionError.from({ _tag: 'Undecodable' }, url) });
            }, Effect.scoped),
        });
        const playing = MutableRef.make<readonly AudioBufferSourceNode[]>([]);
        const silence = (voiceCount: number) =>
            Effect.sync(() => {
                const playingVoices = MutableRef.get(playing);
                Array.take(playingVoices, playingVoices.length - voiceCount).forEach((voice) => voice.stop());
            });
        const load = (source: string | AudioBuffer) => (Predicate.isString(source) ? Cache.get(files, source) : Effect.succeed(source));
        const output = (context: AudioContext) => {
            const silent = WebInteractionError.from({ _tag: 'Silent' }, 'Audio output');
            const started = Effect.tryPromise({ try: () => context.resume(), catch: silent }).pipe(Effect.timeoutOrElse({ duration: late, orElse: () => Effect.fail(silent()) }));
            return context.state === 'running' ? Effect.void : started;
        };
        const heard = (context: AudioContext, buffer: AudioBuffer, { volume, pan }: { readonly volume: number; readonly pan: number }) =>
            Effect.callback<void>((resume) => {
                const voice = new AudioBufferSourceNode(context, { buffer });
                voice
                    .connect(new GainNode(context, { gain: Number.clamp(volume, { minimum: 0, maximum: 1 }) }))
                    .connect(new StereoPannerNode(context, { pan: Number.clamp(pan, { minimum: -1, maximum: 1 }) }))
                    .connect(context.destination);
                MutableRef.update(playing, Array.append(voice));
                voice.addEventListener('ended', () => {
                    MutableRef.update(
                        playing,
                        Array.filter((other) => other !== voice),
                    );
                    resume(Effect.void);
                });
                voice.start();
                return Effect.sync(() => voice.stop());
            });
        yield* Effect.addFinalizer(() => silence(0));
        return {
            preload: (url: string) => Effect.asVoid(Cache.get(files, url)),
            play: Effect.fnUntraced(function* (source: string | AudioBuffer, { volume = 1, pan = 0 }: { readonly volume?: number; readonly pan?: number } = {}) {
                const buffer = yield* load(source);
                const context = yield* RcRef.get(contexts);
                yield* output(context);
                yield* silence(voices - 1);
                yield* heard(context, buffer, { volume, pan });
            }, Effect.scoped),
            stop: silence(0),
            clear: Cache.invalidateAll(files),
        };
    }),
}) {
    static readonly layer = (options?: Parameters<typeof SoundPlayer.make>[0]) => Layer.effect(this, this.make(options));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SoundPlayer };
