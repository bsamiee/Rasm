import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import type { Picture } from '@rasm/web-media/view/picture';
import { VideoPlayer } from '@rasm/web-media/view/video-player';
import { Duration } from 'effect';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const poster = {
    image: { mime: 'image/jpeg', width: 1200, height: 800 },
    src: '/full.jpg',
    sources: [
        { mime: 'image/webp', width: 640, src: '/medium.webp' },
        { mime: 'image/jpeg', width: 400, src: '/small.jpg' },
    ],
    alt: { _tag: 'Described', text: 'Courtyard' },
} as const satisfies typeof Picture.Still.Type;
const video = MediaAsset.cases.video.make({ mime: 'video/mp4', width: 1200, height: 800, duration: Duration.seconds(8), codecs: ['avc1.640028', 'mp4a.40.2'], dynamicRange: { _tag: 'Standard' }, poster: [] });
const videoProps = { video, source: VideoPlayer.Source.cases.Progressive.make({ src: '/walkthrough.mp4' }), poster, active: true, tracks: [{ kind: 'captions', src: '/captions.vtt', srclang: 'en', label: 'English' }] } as const;

const inline = { ...videoProps, playback: VideoPlayer.Playback.cases.Inline.make({ label: 'Walkthrough', controls: 'native' }) };

// --- [TESTS] ---------------------------------------------------------------------------

it('names its native player and sets no poster or preload before reveal', () => {
    const scene = HtmlScene.start(VideoPlayer, inline).current;
    const player = scene.get(Locator.tag('video')).attrs;

    expect(player).toMatchObject({ controls: '', 'aria-label': 'Walkthrough', preload: 'none', width: '1200', height: '800' });
    expect(player?.['poster']).toBeUndefined();
    expect(scene.get(Locator.tag('source')).attrs).toMatchObject({ src: '/walkthrough.mp4', type: 'video/mp4; codecs="avc1.640028, mp4a.40.2"' });
    expect(scene.get(Locator.tag('track')).attrs).toMatchObject({ kind: 'captions', srclang: 'en', src: '/captions.vtt', label: 'English' });
});

it.each([
    { width: 200, density: 2, shown: '/small.jpg' },
    { width: 201, density: 2, shown: '/full.jpg' },
    { width: 900, density: 2, shown: '/full.jpg' },
])('shows $shown, the smallest poster covering $width pixels at density $density or else the widest', ({ width, density, shown }) => {
    const { model } = Story.start(VideoPlayer, inline).send({ _tag: 'Revealed', extent: { width, density } }).current;

    expect(HtmlScene.start(VideoPlayer, inline).given(model).current.get(Locator.tag('video')).attrs?.['poster']).toBe(shown);
});

it('allows ambient motion only when enabled, reverses on a user toggle and respects reduced-motion changes', () => {
    const props = { ...videoProps, playback: VideoPlayer.Playback.cases.Ambient.make({}) };
    const state = Story.start(VideoPlayer, props)
        .send({ _tag: 'Revealed', extent: { width: 200, density: 1 } })
        .send({ _tag: 'PreferredMotion', reduced: true });
    const reduced = HtmlScene.start(VideoPlayer, props).given(state.current.model);
    reduced.expect(Locator.tag('video')).toHaveAttributes({ muted: '', loop: '', preload: 'metadata', controls: false, 'aria-hidden': 'true' });
    reduced.expect(HtmlLocator.role('button', { name: 'Background motion' })).toHaveAttribute('aria-pressed', 'false');
    state.send({ _tag: 'ToggledMotion' });
    const allowed = HtmlScene.start(VideoPlayer, props).given(state.current.model);
    allowed.expect(Locator.tag('video')).toHaveAttribute('preload', 'auto');
    allowed.expect(HtmlLocator.role('button', { name: 'Background motion' })).toHaveAttribute('aria-pressed', 'true');
    state.send({ _tag: 'Blocked' });

    expect(state.current.model.motion).toBe(false);
});
