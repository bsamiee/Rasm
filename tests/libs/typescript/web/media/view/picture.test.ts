import { it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Alt } from '@rasm/web-media/view/alt';
import { Picture } from '@rasm/web-media/view/picture';
import { Effect } from 'effect';
import { HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story, TestHost } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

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

// --- [TESTS] ---------------------------------------------------------------------------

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
    scene.expect(HtmlLocator.role('status')).toHaveText(/Courtyard.*Image failed to load/v);
    scene.expect(HtmlLocator.role('link', { name: 'Open original file' })).toHaveAttributes({ href: '/full.jpg', target: '_blank', rel: 'noreferrer' });
    scene
        .click(HtmlLocator.role('button', { name: 'Try again' }))
        .expect(Locator.tag('picture'))
        .toHaveAttribute('data-status', 'loading');

    expect(scene.view).toMatchObject({ _tag: 'Element', tag: 'picture', elementKey: '1' });

    const loaded = Story.start(Picture, picture).send({ _tag: 'Loaded' }).emitted({ _tag: 'Loaded' });
    loaded.props({ ...picture, sizes: '40vw' });

    expect(loaded.current.model).toStrictEqual({ status: 'loaded', attempt: 0 });

    loaded.props({ ...picture, src: '/replacement.jpg' });

    expect(loaded.current.model).toStrictEqual({ status: 'loading', attempt: 1 });
});

it.live(
    'server-renders Picture into a valid HTML document',
    Effect.fnUntraced(function* () {
        const renderedPicture = yield* HtmlServer.renderToHtml(Picture, picture);
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Picture</title></head><body><!--app-html--></body></html>', renderedPicture));
    }, Effect.provide(TestHost.layer())),
);
