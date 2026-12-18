import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import type { Picture } from '@rasm/web-media/view/picture';
import { VideoPlayer } from '@rasm/web-media/view/video-player';
import { Duration } from 'effect';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const still = {
    image: { mime: 'image/jpeg', width: 1200, height: 800, dynamicRange: { _tag: 'High', transfer: 'pq' }, color: '#011c30' },
    src: '/full.jpg',
    sources: [
        { mime: 'image/webp', width: 400, src: '/small.webp' },
        { mime: 'image/jxl', width: 800, src: '/large.jxl' },
        { mime: 'image/jpeg', width: 400, src: '/small.jpg' },
    ],
    alt: { _tag: 'Described', text: 'Courtyard' },
} as const satisfies typeof Picture.Still.Type;
const video = MediaAsset.cases.video.make({ mime: 'video/mp4', width: 1200, height: 800, duration: Duration.seconds(8), codecs: ['avc1.640028', 'mp4a.40.2'], dynamicRange: { _tag: 'Standard' }, poster: [] });
const videoProps = { video, source: VideoPlayer.Source.cases.Progressive.make({ src: '/walkthrough.mp4' }), poster: still, active: true, tracks: [{ kind: 'captions', src: '/captions.vtt', srclang: 'en', label: 'English' }] } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('chooses the smallest matching poster large enough for revealed pixel density and provides accessible captions', () => {
    const props = { ...videoProps, playback: VideoPlayer.Playback.cases.Inline.make({ label: 'Walkthrough', controls: 'native' }) };
    const scene = HtmlScene.start(VideoPlayer, props);
    scene.expect(Locator.tag('video')).toHaveAttributes({ controls: '', 'aria-label': 'Walkthrough', preload: 'none', poster: false });
    scene.expect(Locator.tag('track')).toHaveAttributes({ kind: 'captions', srclang: 'en', src: '/captions.vtt', label: 'English' });
    const posterFor = (width: number, density: number) => {
        const { model } = Story.start(VideoPlayer, props).send({ _tag: 'Revealed', extent: { width, density } }).current;
        return HtmlScene.start(VideoPlayer, props).given(model).get(Locator.tag('video')).attrs?.['poster'];
    };

    expect([posterFor(190, 2), posterFor(300, 2), posterFor(900, 2)]).toStrictEqual(['/small.jpg', '/full.jpg', '/full.jpg']);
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
