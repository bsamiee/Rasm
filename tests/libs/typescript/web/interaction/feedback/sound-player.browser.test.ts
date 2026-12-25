import { assert, layer } from '@effect/vitest';
import { SoundPlayer } from '@rasm/web-interaction/feedback/sound-player';
import { Effect, Layer } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { vi } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provide(SoundPlayer.layer({ late: '20 millis' }), FetchHttpClient.layer), { excludeTestServices: true })('SoundPlayer', (it) => {
    it.effect(
        'gives a sound up on a device whose output never starts',
        Effect.fnUntraced(function* () {
            vi.spyOn(BaseAudioContext.prototype, 'state', 'get').mockReturnValue('suspended');
            vi.spyOn(AudioContext.prototype, 'resume').mockReturnValue(Promise.withResolvers<void>().promise);
            const player = yield* SoundPlayer;
            const failure = yield* Effect.flip(player.play(new AudioBuffer({ length: 8000, sampleRate: 8000 })));
            assert.deepStrictEqual([failure._tag, failure.message], ['WebInteractionError', 'Audio output: silent']);
        }),
    );

    it.effect(
        'names the sound it cannot read',
        Effect.fnUntraced(function* () {
            const player = yield* SoundPlayer;
            const failure = yield* Effect.flip(player.preload('data:audio/wav;base64,AAAA'));
            assert.deepStrictEqual([failure._tag, failure.message], ['WebInteractionError', 'data:audio/wav;base64,AAAA: undecodable']);
        }),
    );
});
