import { layer } from '@effect/vitest';
import { SoundPlayer } from '@rasm/web-interaction/feedback/sound-player';
import { Array, Effect, Fiber, Layer } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { userEvent } from 'vitest/browser';

// --- [VALUES] --------------------------------------------------------------------------

const rate = 8000;

// --- [FIXTURES] ------------------------------------------------------------------------

const allowed = Effect.promise(() => userEvent.click(document.body));

const tone = (seconds: number) => {
    const samples = Array.makeBy(seconds * rate, (at) => 128 + Math.round(64 * Math.sin((at * 440 * 2 * Math.PI) / rate)));
    const text = (word: string) => [...word].map((letter) => letter.charCodeAt(0));
    const number = (value: number, bytes: number) => Array.makeBy(bytes, (at) => (value >>> (8 * at)) & 0xff);
    const format = [...text('fmt '), ...number(16, 4), ...number(1, 2), ...number(1, 2), ...number(rate, 4), ...number(rate, 4), ...number(1, 2), ...number(8, 2)];
    const body = [...text('WAVE'), ...format, ...text('data'), ...number(samples.length, 4), ...samples];
    return `data:audio/wav;base64,${Uint8Array.from([...text('RIFF'), ...number(body.length, 4), ...body]).toBase64()}`;
};

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provide(SoundPlayer.layer({ voices: 1 }), FetchHttpClient.layer), { excludeTestServices: true })('SoundPlayer', (it) => {
    it.effect(
        'plays a sound to its end, and gives its place to the next one',
        Effect.fnUntraced(function* () {
            const player = yield* SoundPlayer;
            yield* allowed;
            const short = tone(0.05);
            const long = tone(30);
            yield* Effect.forEach([short, long], player.preload, { discard: true });
            yield* player.play(short, { volume: 0.2, pan: -1 });
            const playing = yield* Effect.forkChild(player.play(long), { startImmediately: true });
            yield* player.play(short);
            yield* Fiber.join(playing).pipe(Effect.timeout('5 seconds'));
        }),
    );
});
