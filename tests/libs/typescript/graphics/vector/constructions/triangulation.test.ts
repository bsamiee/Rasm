import { assert, describe, it } from '@effect/vitest';
import { Triangulation } from '@rasm/vector/constructions/triangulation';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Number, Predicate, Result } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const trianglesOf = ({ vertices, indices }: Triangulation) =>
    Array.chunksOf(indices, 3)
        .filter(Predicate.isTupleOf(3))
        .map(([first, second, third]) => {
            const a = Array.getUnsafe(vertices, first);
            const b = Array.getUnsafe(vertices, second);
            const c = Array.getUnsafe(vertices, third);
            return {
                area: Math.abs(Point.cross(Point.subtract(b, a), Point.subtract(c, a))) / 2,
                center: Point.scale(Point.add(Point.add(a, b), c), 1 / 3),
                angles: [Point.angle(Point.subtract(b, a), Point.subtract(c, a)), Point.angle(Point.subtract(a, b), Point.subtract(c, b)), Point.angle(Point.subtract(a, c), Point.subtract(b, c))],
            };
        });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Triangulation, () => {
    it('meshes an empty region as nothing', () => {
        const { vertices, indices, deviation } = Triangulation.of(Region.empty, Path.Tolerance.make(1));
        assert.deepStrictEqual({ vertices, indices, deviation }, { vertices: [], indices: [], deviation: 0 });
    });

    it('fills around a hole and its island with triangles up to the largest area', () => {
        const outer = Box.make({ x: 0, y: 0, width: 40, height: 40 });
        const hole = Box.make({ x: 10, y: 10, width: 20, height: 20 });
        const island = Box.make({ x: 16, y: 16, width: 8, height: 8 });
        const region = Region.of(Path.concat(Path.fromShape({ _tag: 'Rect', ...outer }), Path.fromShape({ _tag: 'Rect', ...hole }).reverse(), Path.fromShape({ _tag: 'Rect', ...island })));
        const mesh = Triangulation.of(region, Path.Tolerance.make(1)).refine({ maxArea: 25 }).pipe(Result.getOrThrow);
        assert.strictEqual(mesh.indices.length % 3, 0);
        const triangles = trianglesOf(mesh);
        assert.closeTo(Number.sumAll(triangles.map(({ area }) => area)), 40 ** 2 - 20 ** 2 + 8 ** 2, 1e-6);
        assert.deepStrictEqual(
            triangles.filter(({ area }) => !Number.between(area, { minimum: 1e-6, maximum: 25 + 1e-6 })),
            [],
        );
        assert.deepStrictEqual(
            triangles.filter(({ center }) => !outer.containsPoint(center)),
            [],
        );
        assert.deepStrictEqual(
            triangles.filter(({ center }) => hole.containsPoint(center)).filter(({ center }) => !island.containsPoint(center)),
            [],
        );
        assert.isBelow(mesh.deviation, 1e-6);
    });

    it('raises every angle in an elongated rectangle to the smallest allowed', () => {
        const rectangle = Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 6 }));
        const triangles = Triangulation.of(rectangle, Path.Tolerance.make(0.5)).refine({ minAngle: 0.3 }).pipe(Result.getOrThrow, trianglesOf);
        assert.closeTo(Number.sumAll(triangles.map(({ area }) => area)), 40 * 6, 1e-6);
        assert.deepStrictEqual(
            triangles.filter(({ angles }) => angles.some((angle) => angle < 0.3 - 1e-9)),
            [],
        );
    });

    it('refuses an angle past the largest refinement reaches', () => {
        const mesh = Triangulation.of(Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 4, height: 6 })), Path.Tolerance.make(0.5));
        assert.deepStrictEqual(
            [20.7, 20.8].map((degrees) => Result.isSuccess(mesh.refine({ minAngle: (degrees * Math.PI) / 180 }))),
            [true, false],
        );
    });

    it('stops at a corner of the region sharper than the angle it refines to', () => {
        const sliver = Region.of(Path.fromPolygons([[Point.zero, Point.of(40, 0), Point.of(40, 3)]]));
        const mesh = Triangulation.of(sliver, Path.Tolerance.make(0.5)).refine().pipe(Result.getOrThrow);
        assert.closeTo(Number.sumAll(trianglesOf(mesh).map(({ area }) => area)), (40 * 3) / 2, 1e-6);
        assert.isBelow(mesh.deviation, 1e-6);
    });
});
