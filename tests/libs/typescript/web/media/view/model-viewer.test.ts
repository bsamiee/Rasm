import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { ModelViewer } from '@rasm/web-media/view/model-viewer';
import { Picture } from '@rasm/web-media/view/picture';
import { HtmlScene } from 'effect/ui/html/testing';
import { Locator, Scene, Story } from 'effect/ui/testing';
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

// --- [COMPOSITION] ---------------------------------------------------------------------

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
