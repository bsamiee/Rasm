import { booleanOpWithPolyTree, ClipType, type PolyPath64, PolyTree64, scalePathD } from 'clipper2-ts';
import earcut, { deviation, flatten, refine } from 'earcut';
import { Array, Number, Schema, Struct } from 'effect';
import { PolygonKernel } from '#/kernels/polygon';
import type { Path } from '#/path';
import { Point } from '#/point';
import type { Region } from '#/region';

// --- [MODELS] --------------------------------------------------------------------------

class Triangulation extends Schema.Class<Triangulation, { readonly brand: unique symbol }>('Triangulation')({
    vertices: Schema.Array(Point),
    indices: Schema.Array(Schema.Int),
    deviation: Schema.Finite,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (region: Region, tolerance: typeof Path.Tolerance.Type): Triangulation => {
        const grid = PolygonKernel.grid([region.path]);
        const tree = new PolyTree64();
        booleanOpWithPolyTree(ClipType.Union, grid.rings(region.path, tolerance).closed, null, tree, PolygonKernel.fillRule[region.fillRule]);
        const meshes = triangulate(tree, 1 / grid.scale);
        const [, indices] = Array.mapAccum(meshes, 0, (base, mesh) => [base + mesh.vertices.length, mesh.indices.map(Number.sum(base))]);
        return Triangulation.make({ vertices: meshes.flatMap(Struct.get('vertices')), indices: indices.flat(), deviation: Number.ReducerMax.combineAll([0, ...meshes.map(Struct.get('deviation'))]) });
    };

    // --- [OPERATIONS]

    refined(): Triangulation {
        const indices = [...this.indices];
        refine(indices, this.vertices.flatMap(Point.toTuple));
        return Triangulation.make({ vertices: this.vertices, indices, deviation: this.deviation });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const childrenOf = (node: PolyPath64): readonly PolyPath64[] => globalThis.Array.from({ length: node.count }, (_, index) => node.child(index));

const triangulate = (parent: PolyPath64, scale: number): readonly Pick<Triangulation, 'vertices' | 'indices' | 'deviation'>[] =>
    childrenOf(parent).flatMap((outer) => {
        const nested = childrenOf(outer);
        const rings = [outer, ...nested].flatMap((node) => Array.fromNullishOr(node.poly)).map((ring) => scalePathD(ring, scale).map(({ x, y }) => Point.of(x, y)));
        const { vertices, holes } = flatten(rings.map((ring) => ring.map(Point.toTuple)));
        const indices = earcut(vertices, holes);
        return [{ vertices: rings.flat(), indices, deviation: deviation(vertices, holes, 2, indices) }, ...nested.flatMap((hole) => triangulate(hole, scale))];
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
