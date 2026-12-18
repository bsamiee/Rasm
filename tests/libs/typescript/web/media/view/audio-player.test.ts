import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { Duration } from 'effect';
import { HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('renders normalized audio waveform and progress, clamps beyond the duration, and defers preloading until revealed', () => {
    const audio = MediaAsset.cases.audio.make({ mime: 'audio/wav', duration: Duration.seconds(4), codecs: ['pcm-s16'], peaks: Uint8Array.of(0, 255, 128, 0) });
    const props = { audio, src: '/narration.wav', label: 'Narration' };
    const scene = HtmlScene.start(AudioPlayer, props);
    scene.expect(Locator.tag('audio')).toHaveAttributes({ controls: '', preload: 'none', 'aria-label': 'Narration' });
    scene.expect(Locator.tag('source')).toHaveAttribute('type', 'audio/wav; codecs="pcm-s16"');
    scene.expect(Locator.attr('data-audio-peaks')).toHaveAttribute('d', 'M0.5 127.5L1.5 0L2.5 63.5L3.5 127.5L3.5 127.5L2.5 191.5L1.5 255L0.5 127.5Z');
    scene.expect(Locator.attr('data-audio-played')).toBeAbsent();
    const story = Story.start(AudioPlayer, props).send({ _tag: 'Revealed' }).send({ _tag: 'Progressed', time: 2 });
    const half = HtmlScene.start(AudioPlayer, props).given(story.current.model);
    half.expect(Locator.tag('audio')).toHaveAttribute('preload', 'metadata');
    half.expect(Locator.attr('data-audio-played')).toHaveAttribute('d', 'M0.5 127.5L1.5 0L1.5 255L0.5 127.5Z');
    story.send({ _tag: 'Progressed', time: 15 });
    const complete = HtmlScene.start(AudioPlayer, props).given(story.current.model);

    expect(complete.get(Locator.attr('data-audio-played')).attrs?.['d']).toBe(complete.get(Locator.attr('data-audio-peaks')).attrs?.['d']);
});
