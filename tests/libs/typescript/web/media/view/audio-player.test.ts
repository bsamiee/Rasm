import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { Duration } from 'effect';
import { HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const props = { audio: MediaAsset.cases.audio.make({ mime: 'audio/wav', duration: Duration.seconds(4), codecs: ['pcm-s16'], peaks: Uint8Array.of(0, 255, 128, 0) }), src: '/narration.wav', label: 'Narration' };

// --- [TESTS] ---------------------------------------------------------------------------

it('names its native player and preloads metadata once revealed', () => {
    const shown = HtmlScene.start(AudioPlayer, props).current;
    const revealed = HtmlScene.start(AudioPlayer, props).given(Story.start(AudioPlayer, props).send({ _tag: 'Revealed' }).current.model).current;

    expect([shown, revealed].map((scene) => scene.get(Locator.tag('audio')).attrs)).toMatchObject([{ controls: '', preload: 'none', 'aria-label': 'Narration' }, { preload: 'metadata' }]);
    expect(shown.get(Locator.tag('source')).attrs).toMatchObject({ type: 'audio/wav; codecs="pcm-s16"' });
});

it.each([
    { time: -1, played: [] },
    { time: 0, played: [] },
    { time: 1.499, played: ['M0.5 127.5L0.5 127.5Z'] },
    { time: 1.5, played: ['M0.5 127.5L1.5 0L1.5 255L0.5 127.5Z'] },
    { time: 15, played: ['M0.5 127.5L1.5 0L2.5 63.5L3.5 127.5L3.5 127.5L2.5 191.5L1.5 255L0.5 127.5Z'] },
])('overlays what has played of a 4 second waveform at $time seconds', ({ time, played }) => {
    const scene = HtmlScene.start(AudioPlayer, props).given(Story.start(AudioPlayer, props).send({ _tag: 'Progressed', time }).current.model);

    scene.expect(Locator.attr('data-audio-peaks')).toHaveAttribute('d', 'M0.5 127.5L1.5 0L2.5 63.5L3.5 127.5L3.5 127.5L2.5 191.5L1.5 255L0.5 127.5Z');

    expect(scene.all(Locator.attr('data-audio-played')).map(({ attrs }) => attrs?.['d'])).toStrictEqual(played);
});
