import { assert, it } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { RubberBand } from '@rasm/web-motion/rubber-band';
import { PanZoomTransform } from '@rasm/web-ui/pan-zoom/transform';
import { Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const viewport = { width: 400, height: 300 };

const sheet = Box.make({ x: 100, y: 50, width: 1600, height: 900 });

const assertClose = (actual: Point, expected: Point) => {
    assert.closeTo(actual.x, expected.x, 1e-9);
    assert.closeTo(actual.y, expected.y, 1e-9);
};

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps the point under the pointer still while it zooms and turns, and shows a stored center in the middle of another viewport', () => {
    const start = PanZoomTransform.make({ center: Point.of(320, 180), scale: 0.5, angle: 0.3 });
    const pointer = Point.of(90, -60);
    const zoomed = start.zoom(2, { origin: pointer, angle: 1.2 });
    assertClose(zoomed.toOffset(start.toPlane(pointer)), pointer);
    assertClose(zoomed.toMatrix(viewport).apply(start.toPlane(pointer)), Point.of(290, 90));
    const stored = Schema.decodeSync(PanZoomTransform)(Schema.encodeSync(PanZoomTransform)(start));
    assertClose(stored.toMatrix({ width: 1200, height: 90 }).apply(Point.of(320, 180)), Point.of(600, 45));
});

it('fits a turned sheet inside its margin, and centers a side that is shorter than the viewport', () => {
    const upright = PanZoomTransform.fit(sheet, viewport, { margin: 20 });
    assert.closeTo(upright.scale, 360 / 1600, 1e-12);
    const quarter = PanZoomTransform.fit(sheet, viewport, { margin: 20, angle: Math.PI / 2 });
    assert.closeTo(quarter.scale, 260 / 1600, 1e-12);
    const { x, y, width, height } = sheet.transform(quarter.toMatrix(viewport));
    assertClose(Point.of(x + width / 2, y + height / 2), Point.of(200, 150));
    assertClose(Point.of(width, height), Point.of(146.25, 260));
});

it('stops a sheet at its edge, or resists the pull and removes that resistance before the next gesture', () => {
    const bounds = Option.some(sheet);
    const overscrolled = PanZoomTransform.make({ center: Point.of(100, 500), scale: 1 });
    assert.strictEqual(sheet.transform(overscrolled.clamp(bounds, viewport).toMatrix(viewport)).minX, 0);
    const rubberBand = RubberBand.make({});
    const resisted = overscrolled.clamp(bounds, viewport, rubberBand);
    const edge = sheet.transform(resisted.toMatrix(viewport)).minX;
    assert.isAbove(edge, 0);
    assert.isBelow(edge, 200);
    assertClose(resisted.withoutResistance(bounds, viewport, rubberBand).center, overscrolled.center);
});

it('brings a box into view by the shortest way, and leaves one in view where it is', () => {
    const start = PanZoomTransform.make({ scale: 2 });
    const hidden = Box.make({ x: 380, y: 100, width: 60, height: 20 });
    assertClose(start.reveal(hidden, viewport, 10).toOffset(Point.zero), Point.of(-50, 0));
    assert.strictEqual(start.reveal(Box.make({ x: 50, y: 50, width: 10, height: 10 }), viewport, 10), start);
});

it('interpolates a zoom with the point both transforms share standing still', () => {
    const start = PanZoomTransform.make({ center: Point.of(0, 0), scale: 1 });
    const pivot = Point.of(120, 40);
    const target = start.zoom(8, { origin: pivot });
    const midway = start.interpolate(target, 0.5);
    assert.closeTo(midway.scale, Math.sqrt(8), 1e-12);
    assertClose(midway.toOffset(pivot), pivot);
    assert.closeTo(PanZoomTransform.make({ angle: 3 }).interpolate(PanZoomTransform.make({ angle: -3 }), 1).angle, 2 * Math.PI - 3, 1e-12);
});

it('widens a lattice by doubling, so its lines never stand closer than asked', () => {
    assert.deepStrictEqual(
        [4, 1, 0.5, 0.1].map((scale) => PanZoomTransform.make({ scale }).interval({ spacing: 24, minimum: 12 })),
        [24, 24, 24, 192],
    );
});
