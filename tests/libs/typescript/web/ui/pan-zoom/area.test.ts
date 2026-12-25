import { assert, it } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { PanZoomArea } from '@rasm/web-ui/pan-zoom/area';
import { Html } from 'effect/ui/html';
import { HtmlScene } from 'effect/ui/html/testing';
import { Locator } from 'effect/ui/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it('leaves a press to the page until its viewport is measured', () => {
    const scene = HtmlScene.start(PanZoomArea, PanZoomArea.Options.make({ label: 'Site plan', bounds: Box.make({ x: 0, y: 0, width: 640, height: 480 }) }), { elements: Html.vocabulary, view: ({ frame, plane }, h) => frame(h.div).children(plane(h.div)) });
    const { attrs = {} } = scene.current.get(Locator.attr('data-pan-zoom-area'));

    assert.include(attrs, { role: 'group', 'aria-label': 'Site plan', tabindex: '0' });
    assert.notProperty(attrs, 'data-pannable');
});
