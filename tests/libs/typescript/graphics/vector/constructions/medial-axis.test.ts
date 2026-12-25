import { assert, describe, it } from '@effect/vitest';
import { MedialAxis } from '@rasm/vector/constructions/medial-axis';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { Array, Number, Option, Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(MedialAxis, () => {
    const axis = Result.getOrThrow(MedialAxis.of(Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 10 })), { applySat: false }));

    it.each([
        { parts: 'the spine and a branch into each corner', medialAxis: axis, length: 30 + 4 * 5 * Math.SQRT2 },
        { parts: 'the spine alone once the scale axis prunes the corners', medialAxis: Result.getOrThrow(axis.pruneScaleAxis(2)), length: 30 },
    ])('draws $parts through the centers of disks that touch the nearest sides', ({ medialAxis, length }) => {
        const skeleton = PathMeasure.of(medialAxis.skeleton);
        assert.closeTo(skeleton.length, length, 1e-6);
        assert.closeTo(Option.getOrThrow(skeleton.closest(Point.of(5, 5))).distance, 0, 1e-6);
        assert.closeTo(Option.getOrThrow(skeleton.closest(Point.of(35, 5))).distance, 0, 1e-6);
        assert.closeTo(Option.getOrThrow(medialAxis.radius).max, 5, 0.05);
        assert.deepStrictEqual(
            medialAxis.disks.filter(({ center: { x, y }, radius }) => Math.abs(radius - Math.min(x, 40 - x, y, 10 - y)) > 0.05),
            [],
        );
    });

    it('writes an axis as numeric disks that survive JSON transport', () => {
        const json = MedialAxis.pipe(Schema.toCodecJson, Schema.fromJsonString);
        const wire = Schema.encodeSync(json)(axis);
        const { disks } = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ disks: Schema.Array(Schema.Struct({ center: Point, radius: Schema.Finite })) })))(wire);
        assert.closeTo(Number.ReducerMax.combineAll(disks.map(({ radius }) => radius)), 5, 0.05);
        assert.deepStrictEqual(Schema.decodeSync(json)(wire), axis);
    });

    it('ranks the spine of a rectangle above the branches into its corners', () => {
        const saliences = axis.branches
            .flatMap(({ salience }) => Option.toArray(salience))
            .map((share) => Number.round(share, 6))
            .toSorted(Number.Order);
        assert.deepStrictEqual(Array.dedupe(saliences), [Number.round(10 / (5 * Math.SQRT2), 6), (2 * 35 + 10) / 10]);
    });

    it('reads one transform for every scale it is pruned to', () => {
        const region = Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 10 }));
        const scales = [1, 1.2, 2];
        const fullAxis = Result.getOrThrow(MedialAxis.of(region, { applySat: false }));
        const lengths = scales.map((scale) => PathMeasure.of(Result.getOrThrow(fullAxis.pruneScaleAxis(scale)).skeleton).length);
        const separateLengths = scales.map((satScale) => PathMeasure.of(Result.getOrThrow(MedialAxis.of(Region.of(region.path), { satScale })).skeleton).length);
        assert.deepStrictEqual(lengths, separateLengths);
    });

    it('draws a finished axis with fewer disks within a distance', () => {
        const bulb = Result.getOrThrow(MedialAxis.of(Region.of(Path.fromShape({ _tag: 'Ellipse', cx: 0, cy: 0, rx: 20, ry: 8 })), { simplify: false }));
        const simple = Result.getOrThrow(bulb.simplify(0.1));
        const outline = PathMeasure.of(bulb.skeleton);
        assert.isBelow(simple.disks.length, bulb.disks.length);
        assert.deepStrictEqual(
            simple.disks.filter(({ center }) => Option.getOrThrow(outline.closest(center)).distance > 0.1),
            [],
        );
    });

    it('finds the widest place of a shape off its middle', () => {
        const bulb = Region.unionAll([Region.of(Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: 10 })), Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: -2, width: 40, height: 4 }))]);
        const { center, radius } = Option.getOrThrow(Result.getOrThrow(MedialAxis.of(bulb)).widest);
        assert.closeTo(Point.distance(center, Point.zero), 0, 0.1);
        assert.closeTo(radius, 10, 0.1);
    });

    it('finds no disks in an empty region', () => {
        const { disks, radius } = Result.getOrThrow(MedialAxis.of(Region.empty));
        assert.deepStrictEqual({ disks, radius }, { disks: [], radius: Option.none() });
    });

    it('refuses a scale that is not a number', () => {
        assert.strictEqual(MedialAxis.of(Region.empty, { satScale: Number.Number.NaN }).pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidArgument');
    });
});
