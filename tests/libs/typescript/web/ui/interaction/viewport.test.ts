import { assert, it } from '@effect/vitest';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Effect, Number, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const viewOptions = Viewport.Options.make({ step: 2, bounds: { minimum: 0.5, maximum: 3 }, keys: true });

const still = { angle: 0, velocity: { x: 0, y: 0 } };

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'preserves the content point under an off-centre zoom and bounds translation by measured room',
    Effect.fnUntraced(function* () {
        const story = yield* Story.make(Viewport, viewOptions);
        story.send(Viewport.Action.Measured({ box: 'frame', size: { width: 100, height: 80 } }));
        story.send(Viewport.Action.Measured({ box: 'content', size: { width: 200, height: 140 } }));
        const transitions = [
            { action: Viewport.Action.Moved({ change: { ...still, factor: 2, origin: { x: 75, y: 25 }, delta: { x: 0, y: 0 } } }), expected: [2, -25, 15] as const },
            { action: Viewport.Action.Moved({ change: { ...still, factor: 1, origin: { x: 0, y: 0 }, delta: { x: 500, y: -500 } } }), expected: [2, 150, -100] as const },
            { action: Viewport.Action.Moved({ change: { ...still, factor: 10, origin: { x: 50, y: 40 }, delta: { x: 0, y: 0 } } }), expected: [3, 225, -150] as const },
            { action: Viewport.Action.Measured({ box: 'frame', size: { width: 1000, height: 1000 } }), expected: [3, 0, 0] as const },
            { action: Viewport.Action.Moved({ change: { ...still, factor: 0.01, origin: { x: 500, y: 500 }, delta: { x: 0, y: 0 } } }), expected: [0.5, 0, 0] as const },
            { action: Viewport.Action.Reset(), expected: [1, 0, 0] as const },
        ];
        const trace = transitions.map(({ action, expected }) => {
            const { scale, x, y } = story.send(action).emitted(Viewport.Events.Changed({ scale: expected[0], x: expected[1], y: expected[2] })).current.model;
            return [scale, x + 0, y + 0] as const;
        });
        assert.deepStrictEqual(
            trace,
            transitions.map(({ expected }) => expected),
        );
    }),
);

it('renders the transformed surface and exposes keyboard zoom controls with an associated frame', () => {
    const scene = HtmlScene.start(Viewport, viewOptions, { elements: Html.vocabulary, view: (p, h) => h.div(p.frame(h.div).children(p.surface(h.div)), p.toolbar(h.div).children(p.zoomIn(h.button).children('Zoom in'), p.zoomOut(h.button).children('Zoom out'), p.reset(h.button).children('Reset'))) }).given({
        scale: 2,
        x: -40,
        y: 15,
        frame: { width: 100, height: 80 },
        content: { width: 200, height: 140 },
    });
    scene.expect(Locator.attr('data-viewport')).toHaveAttributes({ tabindex: '0', 'data-pannable': '' });
    scene.expect(Locator.attr('data-viewport-surface')).toHaveStyle({ transform: 'translate3d(-40px, 15px, 0) scale(2)' });
    scene.expect(HtmlLocator.role('toolbar', { name: 'Zoom' })).toExist();
    const frameId = Schema.decodeUnknownSync(Schema.NonEmptyString)(scene.current.get(Locator.attr('data-viewport')).attrs?.['id']);
    assert.lengthOf(scene.current.all(Locator.attr('id', frameId)), 1);
    scene.expect(HtmlLocator.role('button', { name: 'Zoom out' })).toHaveAttributes({ 'aria-controls': frameId, tabindex: '0' });
    scene.expect(HtmlLocator.role('button', { name: 'Zoom in' })).toHaveAttributes({ 'aria-controls': frameId, tabindex: '-1' });
    scene.expect(HtmlLocator.role('button', { name: 'Reset' })).toHaveAttributes({ 'aria-controls': frameId, tabindex: '-1' });
});

it.effect('maintains Viewport scale bounds across generated stories with Story.check', () =>
    Story.check(Viewport, viewOptions, {
        seed: 2031,
        runs: 25,
        messages: Schema.TaggedUnion({
            Reset: {},
            Moved: {
                change: Schema.Struct({
                    factor: Schema.Literals([0.25, 0.5, 1, 2, 5]),
                    origin: Schema.Struct({ x: Schema.Literals([0, 50]), y: Schema.Literals([0, 40]) }),
                    delta: Schema.Struct({ x: Schema.Literals([-100, 0, 100]), y: Schema.Literals([-100, 0, 100]) }),
                    angle: Schema.Literal(0),
                    velocity: Schema.Struct({ x: Schema.Literal(0), y: Schema.Literal(0) }),
                }),
            },
        }),
        invariant: ({ model }) => Number.between(viewOptions.bounds)(model.scale),
    }),
);
