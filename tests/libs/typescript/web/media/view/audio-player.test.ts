import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { Duration } from 'effect';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const props = { audio: MediaAsset.cases.audio.make({ mime: 'audio/wav', duration: Duration.seconds(4), type: 'audio/wav', peaks: Uint8Array.of(0, 255, 128, 0) }), src: '/narration.wav', label: 'Narration' };

// --- [TESTS] ---------------------------------------------------------------------------

it('names its native player and preloads metadata once revealed', () => {
    const shown = HtmlScene.start(AudioPlayer, props).current;
    const revealed = HtmlScene.start(AudioPlayer, props).given(Story.start(AudioPlayer, props).send({ _tag: 'Revealed' }).current.model).current;

    expect([shown, revealed].map((scene) => scene.get(Locator.tag('audio')).attrs)).toMatchObject([{ src: '/narration.wav', controls: '', preload: 'none', 'aria-label': 'Narration' }, { preload: 'metadata' }]);
});

it.each([
    { time: -1, share: '0%', reads: '0 seconds of 4 seconds' },
    { time: 0, share: '0%', reads: '0 seconds of 4 seconds' },
    { time: 1, share: '25%', reads: '1 second of 4 seconds' },
    { time: 15, share: '100%', reads: '4 seconds of 4 seconds' },
])('fills $share of a 4 second waveform at $time seconds, and says how far it is', ({ time, share, reads }) => {
    const scene = HtmlScene.start(AudioPlayer, props).given(Story.start(AudioPlayer, props).send({ _tag: 'Progressed', time }).current.model);
    const [peaks, played] = [Locator.attr('data-audio-peaks'), Locator.attr('data-audio-played')].map((path) => scene.get(path).attrs);

    scene.expect(HtmlLocator.role('slider', { name: 'Playback position' })).toHaveAttribute('aria-valuetext', reads);

    expect(peaks?.['d']).toBe('M0.5 127.5L1.5 0L2.5 63.5L3.5 127.5L3.5 127.5L2.5 191.5L1.5 255L0.5 127.5Z');
    expect(played?.['d']).toBe(peaks?.['d']);
    expect(played?.['style']).toContain(`--slider-indicator-size:${share}`);
});

it('draws no slider for a recording without peaks', () => {
    const scene = HtmlScene.start(AudioPlayer, { ...props, audio: { ...props.audio, peaks: new Uint8Array() } });

    expect(scene.all(HtmlLocator.role('slider'))).toStrictEqual([]);
});
