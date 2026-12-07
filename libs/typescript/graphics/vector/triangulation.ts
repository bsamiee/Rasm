import { booleanOpDWithPolyTree, ClipType, type PolyPathD, PolyTreeD } from 'clipper2-ts';
import earcut, { deviation, refine } from 'earcut';
import { Array, Number, Option, Predicate, Schema, Struct } from 'effect';
import { Clipper } from '#/clipper';
import type { Path } from '#/path';
import { Point } from '#/point';

// --- [MODELS] --------------------------------------------------------------------------

class Triangulation extends Schema.Class<Triangulation, { readonly brand: unique symbol }>('Triangulation')({
    vertices: Schema.Array(Point),
    indices: Schema.Array(Schema.Int),
    deviation: Schema.Finite,
}) {
    // --- [CONSTRUCTORS]

    static readonly empty = Triangulation.make({ vertices: [], indices: [], deviation: 0 });
    static readonly of = (path: Path, options?: { readonly fillRule?: keyof typeof Clipper.fillRules; readonly tolerance?: number; readonly precision?: number }): Triangulation => {
        const { tolerance, precision } = Clipper.metrics([path], options);
        const tree = new PolyTreeD();
        booleanOpDWithPolyTree(ClipType.Union, Clipper.toPaths(path, tolerance).closed, null, tree, Clipper.fillRules[options?.fillRule ?? 'nonzero'], precision);
        const meshes = childrenOf(tree).flatMap(triangulateNode);
        const [, indices] = Array.mapAccum(meshes, 0, (base, mesh) => [base + mesh.vertices.length, mesh.indices.map(Number.sum(base))]);
        return Triangulation.make({ vertices: meshes.flatMap(Struct.get('vertices')), indices: indices.flat(), deviation: Number.ReducerMax.combineAll([0, ...meshes.map(Struct.get('deviation'))]) });
    };

    // --- [OPERATIONS]

    refined(): Triangulation {
        const indices = [...this.indices];
        refine(indices, this.vertices.flatMap(Point.toTuple), 2);
        return Triangulation.make({ vertices: this.vertices, indices, deviation: this.deviation });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const childrenOf = (node: PolyPathD): readonly PolyPathD[] => (node.count === 0 ? [] : Array.makeBy(node.count, (index) => node.child(index)));

const triangulateNode = (outer: PolyPathD): readonly Pick<Triangulation, 'vertices' | 'indices' | 'deviation'>[] =>
    Option.fromNullishOr(outer.poly).pipe(
        Option.filter((ring) => ring.length >= 3),
        Option.map((ring) => {
            const holes = childrenOf(outer);
            const rings = [
                ring,
                ...holes
                    .map(Struct.get('poly'))
                    .filter(Predicate.isNotNull)
                    .filter((hole) => hole.length >= 3),
            ];
            const vertices = rings.flat();
            const coords = vertices.flatMap(Point.toTuple);
            const [, holeIndices] = Array.mapAccum(rings.slice(1), ring.length, (offset, hole) => [offset + hole.length, offset]);
            const indices = earcut(coords, holeIndices, 2);
            return [{ vertices, indices, deviation: deviation(coords, holeIndices, 2, indices) }, ...holes.flatMap(childrenOf).flatMap(triangulateNode)];
        }),
        Option.getOrElse(Array.empty),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
