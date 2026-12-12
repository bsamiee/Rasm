import { it } from '@effect/vitest';
import { assertValidHtml } from '@rasm/testing/web/html';
import { MediaAsset } from '@rasm/web-media/asset';
import { captureModel } from '@rasm/web-media/ingest/capture-model';
import { Alt } from '@rasm/web-media/view/alt';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Gallery } from '@rasm/web-media/view/gallery';
import { Lightbox } from '@rasm/web-media/view/lightbox';
import { ModelViewer } from '@rasm/web-media/view/model-viewer';
import { Picture } from '@rasm/web-media/view/picture';
import { VideoPlayer } from '@rasm/web-media/view/video-player';
import { Duration, Effect } from 'effect';
import { HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Scene, Story, TestHost } from 'effect/ui/testing';
import { expect, vi } from 'vitest';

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
const picture = { ...still, priority: 'critical', sizes: '60vw' } as const;
const items = [still, { ...still, src: '/detail.jpg', alt: { _tag: 'Decorative' } }] as const satisfies readonly [typeof Picture.Still.Type, typeof Picture.Still.Type];
const video = MediaAsset.cases.video.make({ mime: 'video/mp4', width: 1200, height: 800, duration: Duration.seconds(8), codecs: ['avc1.640028', 'mp4a.40.2'], dynamicRange: { _tag: 'Standard' }, poster: [] });
const videoProps = { video, source: VideoPlayer.Source.cases.Progressive.make({ src: '/walkthrough.mp4' }), poster: still, active: true, tracks: [{ kind: 'captions', src: '/captions.vtt', srclang: 'en', label: 'English' }] } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('prioritizes HDR JPEG under a high dynamic-range condition, then preferred SDR-compatible renditions with original fallback', () => {
    const scene = HtmlScene.start(Picture, picture);

    expect(scene.all(Locator.tag('source')).map(({ attrs }) => [attrs?.['media'], attrs?.['type'], attrs?.['srcset'], attrs?.['sizes']])).toStrictEqual([
        ['(dynamic-range: high)', 'image/jpeg', '/small.jpg 400w, /full.jpg 1200w', '60vw'],
        [undefined, 'image/jxl', '/large.jxl 800w', '60vw'],
        [undefined, 'image/webp', '/small.webp 400w', '60vw'],
        [undefined, 'image/jpeg', '/small.jpg 400w, /full.jpg 1200w', '60vw'],
    ]);

    scene.expect(HtmlLocator.role('img', { name: 'Courtyard' })).toHaveAttributes({ src: '/full.jpg', width: '1200', height: '800', fetchpriority: 'high', loading: false });

    expect(Story.head(Story.start(Picture, picture).current)).toMatchObject([
        { _tag: 'Link', attributes: { rel: 'preload', as: 'image', type: 'image/jpeg', media: '(dynamic-range: high)', imagesrcset: '/small.jpg 400w, /full.jpg 1200w', imagesizes: '60vw' } },
        { _tag: 'Link', attributes: { rel: 'preload', as: 'image', type: 'image/jxl', media: 'not all and (dynamic-range: high)', imagesrcset: '/large.jxl 800w', imagesizes: '60vw' } },
    ]);
});

it('selects the original HDR image on high-dynamic-range displays even when only other formats have renditions', () => {
    const props = { ...picture, sources: [{ mime: 'image/webp', width: 400, src: '/small.webp' }] as const };
    const scene = HtmlScene.start(Picture, props);

    expect(scene.all(Locator.tag('source')).map(({ attrs }) => [attrs?.['media'], attrs?.['type'], attrs?.['srcset']])).toStrictEqual([
        ['(dynamic-range: high)', 'image/jpeg', '/full.jpg 1200w'],
        [undefined, 'image/webp', '/small.webp 400w'],
    ]);
    expect(Story.head(Story.start(Picture, props).current)).toMatchObject([
        { _tag: 'Link', attributes: { media: '(dynamic-range: high)', type: 'image/jpeg', imagesrcset: '/full.jpg 1200w' } },
        { _tag: 'Link', attributes: { media: 'not all and (dynamic-range: high)', type: 'image/webp', imagesrcset: '/small.webp 400w' } },
    ]);
});

it('defers offscreen media, uses automatic sizes, hides decorative alternatives and issues no preload', () => {
    const props = { ...picture, priority: 'deferred' as const, alt: Alt.cases.Decorative.make({}) };
    const scene = HtmlScene.start(Picture, props);
    scene.expect(Locator.tag('img')).toHaveAttributes({ alt: '', loading: 'lazy', decoding: 'async', fetchpriority: false });

    expect(scene.all(Locator.tag('source')).map(({ attrs }) => attrs?.['sizes'])).toStrictEqual(['auto, 60vw', 'auto, 60vw', 'auto, 60vw', 'auto, 60vw']);
    expect(Story.head(Story.start(Picture, props).current)).toStrictEqual([]);
});

it('renders recovery controls for a failed picture and remounts after a retry; replacing the URL resets loaded state', () => {
    const story = Story.start(Picture, picture).send({ _tag: 'FailedLoad' });
    const scene = HtmlScene.start(Picture, picture).given(story.current.model);
    scene.expect(HtmlLocator.role('status')).toHaveText(/Image failed to load/u);
    scene.expect(HtmlLocator.role('link', { name: 'Open original file' })).toHaveAttributes({ href: '/full.jpg', target: '_blank', rel: 'noreferrer' });
    scene
        .click(HtmlLocator.role('button', { name: 'Try again' }))
        .expect(Locator.tag('picture'))
        .toHaveAttribute('data-status', 'pending');

    expect(scene.view).toMatchObject({ _tag: 'Element', tag: 'picture', elementKey: '1' });

    const loaded = Story.start(Picture, picture).send({ _tag: 'Loaded' });
    loaded.props({ ...picture, sizes: '40vw' });

    expect(loaded.current.model).toStrictEqual({ status: 'loaded', attempt: 0 });

    loaded.props({ ...picture, src: '/replacement.jpg' });

    expect(loaded.current.model).toStrictEqual({ status: 'pending', attempt: 1 });
});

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

it('reveals a model poster at measured width and supports camera controls, AR and reduced motion', () => {
    const props = { model: MediaAsset.cases.model.make({ mime: 'model/gltf-binary', poster: [] }), src: '/model.glb', poster: still, alt: 'Museum', ar: true };
    const untouched = HtmlScene.start(ModelViewer, props);
    untouched.expect(Locator.tag('model-viewer')).toHaveAttributes({ src: '/model.glb', alt: 'Museum', ar: '', 'camera-controls': '', 'auto-rotate': false });
    untouched.expect(Locator.attr('slot', 'poster')).toBeAbsent();
    const { model } = Story.start(ModelViewer, props).send({ _tag: 'Revealed', width: 230.2 }).send({ _tag: 'PreferredMotion', reduced: false }).current;
    const revealed = HtmlScene.start(ModelViewer, props).given(model);
    revealed.expect(Locator.tag('model-viewer')).toHaveAttribute('auto-rotate', '');
    revealed.expect(Locator.attr('slot', 'poster')).toExist();

    expect(Scene.children(revealed.view, Picture).map(({ props: child }) => child)).toStrictEqual([{ ...still, sizes: '231px', priority: 'visible' }]);
});

it('gives gallery tiles keyboard-accessible names and opens the selected asset from click and keyboard input', async () => {
    const emitted = await Effect.gen(function* () {
        const play = yield* HtmlPlay.make(Gallery, { items, label: 'Project images', row: '160px', index: 0 });
        yield* play.expect(HtmlLocator.role('group', { name: 'Project images' })).toExist();
        const named = HtmlLocator.role('button', { name: 'Courtyard' });
        yield* play.expect(named).toHaveAttribute('tabindex', '0');
        yield* play.click(named);
        const other = HtmlLocator.role('button', { name: /2.*2/u });
        yield* play.focus(other);
        yield* play.keydown(other, 'Enter');
        return play.root.emitted;
    }).pipe(Effect.scoped, Effect.provide(TestHost.layer()), Effect.runPromise);

    expect(emitted).toStrictEqual([
        { _tag: 'Opened', index: 0 },
        { _tag: 'Opened', index: 1 },
    ]);
});

it('emits a single Moved event when clicking an inactive lightbox filmstrip thumb', async () => {
    const emitted = await Effect.gen(function* () {
        const play = yield* HtmlPlay.make(Lightbox, { items, index: 0, open: true, label: 'Project details' });
        const secondThumb = HtmlLocator.role('option', { name: /2.*2/u });
        yield* play.click(secondThumb);
        return play.root.emitted;
    }).pipe(Effect.scoped, Effect.provide(TestHost.layer()), Effect.runPromise);

    expect(emitted).toStrictEqual([{ _tag: 'Moved', index: 1 }]);
});

it('disables navigation at lightbox endpoints and always points original-file action at the selected image', () => {
    const props = { items, index: 0, open: true, label: 'Project details' };
    const first = HtmlScene.start(Lightbox, props);
    first.expect(HtmlLocator.role('button', { name: 'Previous image' })).toBeDisabled();
    first.expect(HtmlLocator.role('button', { name: 'Next image' })).toBeDisabled(false);
    first.expect(HtmlLocator.role('link', { name: 'Open original' })).toHaveAttribute('href', '/full.jpg');
    const last = HtmlScene.start(Lightbox, { ...props, index: 1 });
    last.expect(HtmlLocator.role('button', { name: 'Next image' })).toBeDisabled();
    last.expect(HtmlLocator.role('button', { name: 'Previous image' })).toBeDisabled(false);
    last.expect(HtmlLocator.role('link', { name: 'Open original' })).toHaveAttribute('href', '/detail.jpg');

    expect(Locator.textOf(last.get(HtmlLocator.role('status')))).toMatch(/2.*2/u);
});

it('classifies a missing model-viewer host without allocating an object URL', async () => {
    using createUrl = vi.spyOn(URL, 'createObjectURL');
    const file = new File(['glTF'], 'model.glb', { type: 'model/gltf-binary' });
    const failure = await captureModel(file, 600).pipe(Effect.flip, Effect.runPromise);

    expect(failure).toMatchObject({ reason: { _tag: 'Unavailable' }, subject: '@google/model-viewer' });
    expect(createUrl).not.toHaveBeenCalled();
});

it('exhaustively explores BitmapCanvas status transitions via Story.explore to closure', () => {
    const explored = Story.explore(
        BitmapCanvas,
        { source: new Blob([new Uint8Array([1])], { type: 'image/webp' }), subject: 'thumb', alt: Alt.cases.Decorative.make({}) },
        {
            messages: [{ _tag: 'Loaded' }, { _tag: 'FailedLoad' }, { _tag: 'Reloaded' }],
            transition: ({ message, after }) => after.status === ({ Loaded: 'loaded', FailedLoad: 'failed', Reloaded: 'pending' } as const)[message._tag],
            depth: 4,
        },
    );

    expect(explored.closed).toBe(true);
});

it.live(
    'server-renders Picture and BitmapCanvas into valid HTML documents',
    Effect.fnUntraced(function* () {
        const renderedPicture = yield* HtmlServer.renderToHtml(Picture, picture);
        const renderedCanvas = yield* HtmlServer.renderToHtml(BitmapCanvas, { source: new Blob([new Uint8Array([1])], { type: 'image/webp' }), subject: 'thumb', alt: Alt.cases.Described.make({ text: 'Preview' }) });
        yield* assertValidHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Picture</title></head><body><!--app-html--></body></html>', renderedPicture));
        yield* assertValidHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Canvas</title></head><body><!--app-html--></body></html>', renderedCanvas));
    }, Effect.provide(TestHost.layer())),
);
