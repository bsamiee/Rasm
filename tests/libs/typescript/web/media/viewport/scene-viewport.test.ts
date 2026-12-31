import { assert, it } from '@effect/vitest';
import { SceneViewport } from '@rasm/web-media/viewport/scene-viewport';
import { Number, Schema } from 'effect';
import { HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const TURN = 2 * Math.PI;

// --- [FIXTURES] ------------------------------------------------------------------------

const limits = { azimuth: { minimum: -4, maximum: 4 }, polar: { minimum: 1, maximum: 2 }, scale: { minimum: 0.5, maximum: 3 } };
const limited = SceneViewport.View.make({ azimuth: 0.5, limits });

const props = (view: typeof SceneViewport.View.Type) => ({ source: SceneViewport.Source.cases.Model.make({ src: '/model.glb' }), alt: 'Museum', view });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('stays within the limits of its view whatever is pressed, dragged or reported', () => Story.check(SceneViewport, props(limited), { invariant: ({ model: { aim } }) => (['azimuth', 'polar', 'scale'] as const).every((axis) => Number.between(aim[axis], limits[axis])) }));

it.prop('returns to the side it first showed by the shortest way its limits leave open', [Schema.Finite.check(Schema.isBetween({ minimum: -50, maximum: 50 })), Schema.Literals(['free', 'limited'])], ([azimuth, kind]) => {
    const view = kind === 'free' ? SceneViewport.View.make({ azimuth: 0.5 }) : limited;
    const range = kind === 'free' ? { minimum: -Infinity, maximum: Infinity } : limits.azimuth;
    const from = Number.clamp(azimuth, range);
    const { aim } = Story.start(SceneViewport, props(view))
        .send({ _tag: 'Dragged', aim: { azimuth: from, polar: 1.5, scale: 2 } })
        .send({ _tag: 'Returned' }).model;
    const nearer = [aim.azimuth - TURN, aim.azimuth + TURN].filter((other) => Number.between(other, range) && Math.abs(other - from) < Math.abs(aim.azimuth - from) - 1e-9);

    assert.approximately(Math.cos(aim.azimuth - view.azimuth), 1, 1e-9);
    assert.isTrue(Number.between(aim.azimuth, range));
    assert.deepStrictEqual(nearer, []);
    assert.deepStrictEqual([aim.polar, aim.scale], [view.polar, view.scale]);
});

it.each([
    { reads: 'the right side slightly from above', azimuth: -Math.PI / 2, polar: Math.PI / 4, says: 'right side, from slightly above, 100%' },
    { reads: 'the back at eye level after a turn and a half', azimuth: 3 * Math.PI, polar: Math.PI / 2, says: 'back, 100%' },
])('says $reads once a button was pressed, and nothing while a hand turns it', ({ azimuth, polar, says }) => {
    const story = Story.start(SceneViewport, props(SceneViewport.View.make({ polar: Math.PI / 2 }))).send({ _tag: 'Loaded' });
    const said = HtmlScene.start(SceneViewport, props(SceneViewport.View.make({ polar: Math.PI / 2 }))).given(story.send({ _tag: 'Turned', azimuth, polar: polar - Math.PI / 2, factor: 1 }).model);
    said.expect(Locator.tag('output')).toHaveText(says);
    const dragged = HtmlScene.start(SceneViewport, props(SceneViewport.View.make({ polar: Math.PI / 2 }))).given(story.send({ _tag: 'Dragged', aim: { azimuth, polar, scale: 1 } }).model);
    dragged.expect(Locator.tag('output')).toHaveText('');
});

it.each([
    { stands: 'out of the tab order', status: 'loading', tabindex: false },
    { stands: 'in the tab order', status: 'loaded', tabindex: '0' },
] as const)('stands $stands while its model is $status', ({ status, tabindex }) => {
    const { model } = Story.start(SceneViewport, props(limited));
    const scene = HtmlScene.start(SceneViewport, props(limited)).given({ ...model, status });

    scene.expect(Locator.tag('canvas')).toHaveAttribute('tabindex', tabindex);
});
