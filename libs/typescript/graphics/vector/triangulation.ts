import { booleanOpDWithPolyTree, ClipType, FillRule, type PolyPathD, PolyTreeD } from 'clipper2-ts';
import earcut, { deviation, flatten, refine } from 'earcut';
import { Array, Number, Schema, Struct } from 'effect';
import type { Path } from '#/path';
import { Point } from '#/point';
import { polygons } from '#/polygons';

// --- [MODELS] --------------------------------------------------------------------------

class Triangulation extends Schema.Class<Triangulation, { readonly brand: unique symbol }>('Triangulation')({
    vertices: Schema.Array(Point),
    indices: Schema.Array(Schema.Int),
    deviation: Schema.Finite,
}) {
    // --- [CONSTRUCTORS]

    static readonly empty = Triangulation.make({ vertices: [], indices: [], deviation: 0 });
    static readonly of = (path: Path, { fillRule = FillRule.NonZero, ...options }: { readonly fillRule?: FillRule; readonly tolerance?: number; readonly precision?: number } = {}): Triangulation => {
        const { precision, rings } = polygons([path], options);
        const tree = new PolyTreeD();
        booleanOpDWithPolyTree(ClipType.Union, rings(path).closed, null, tree, fillRule, precision);
        const meshes = triangulate(tree);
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

const childrenOf = (node: PolyPathD): readonly PolyPathD[] => globalThis.Array.from({ length: node.count }, (_, index) => node.child(index));

const triangulate = (parent: PolyPathD): readonly Pick<Triangulation, 'vertices' | 'indices' | 'deviation'>[] =>
    childrenOf(parent).flatMap((outer) => {
        const nested = childrenOf(outer);
        const rings = [outer, ...nested].flatMap((node) => Array.fromNullishOr(node.poly));
        const { vertices, holes } = flatten(rings.map((ring) => ring.map(Point.toTuple)));
        const indices = earcut(vertices, holes);
        return [{ vertices: rings.flat(), indices, deviation: deviation(vertices, holes, 2, indices) }, ...nested.flatMap(triangulate)];
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
