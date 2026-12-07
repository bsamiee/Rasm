import { booleanOpDWithPolyTree, ClipType, type PolyPathD, PolyTreeD } from 'clipper2-ts';
import earcut, { deviation as earcutDeviation, flatten as earcutFlatten, refine as earcutRefine } from 'earcut';
import { Array, Number as Num, Result, Schema, Struct } from 'effect';
import { Clipper } from '#/clipper';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILL_RULES = Struct.pick(Clipper.fillRules, Path.FillRule.literals);

// --- [MODELS] --------------------------------------------------------------------------

class Triangulation extends Schema.Class<Triangulation, { readonly brand: unique symbol }>('Triangulation')({
    vertices: Schema.Array(Point),
    indices: Schema.Array(Schema.Int),
    deviation: Schema.Finite,
}) {
    static readonly empty = Triangulation.make({ vertices: [], indices: [], deviation: 0 });

    static readonly of = (
        path: Path,
        options?: {
            readonly fillRule?: typeof Path.FillRule.Type;
            readonly tolerance?: number;
            readonly precision?: number;
            readonly refine?: boolean;
        },
    ): Triangulation => {
        if (path.isEmpty) {
            return Triangulation.empty;
        }
        const metrics = Clipper.adaptiveMetrics([path]);
        const closedPolys = Clipper.toPaths(path, options?.tolerance ?? metrics.tolerance, true);
        if (closedPolys.length === 0) {
            return Triangulation.empty;
        }
        const polyTree = new PolyTreeD();
        booleanOpDWithPolyTree(ClipType.Union, closedPolys, null, polyTree, FILL_RULES[options?.fillRule ?? 'nonzero'], options?.precision ?? metrics.precision);
        const meshes = childrenOf(polyTree).flatMap((node) => triangulateNode(node, options?.refine ?? false));
        const [, shiftedIndices] = Array.mapAccum(meshes, 0, (base, mesh) => [base + mesh.vertices.length, mesh.indices.map(Num.sum(base))] as const);
        return Triangulation.make({
            vertices: meshes.flatMap(Struct.get('vertices')),
            indices: shiftedIndices.flat(),
            deviation: Num.ReducerMax.combineAll([0, ...meshes.map(Struct.get('deviation'))]),
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const childrenOf = (node: PolyPathD): readonly PolyPathD[] => (node.count === 0 ? [] : Array.makeBy(node.count, (index) => node.child(index)));

const triangulateNode = (outerNode: PolyPathD, shouldRefine: boolean): readonly Pick<Triangulation, 'vertices' | 'indices' | 'deviation'>[] => {
    const outerPoly = outerNode.poly;
    if (outerPoly === null || outerPoly.length < 3) {
        return [];
    }
    const holeNodes = childrenOf(outerNode);
    const holeRings = Array.filterMap(holeNodes, ({ poly }) => (poly !== null && poly.length >= 3 ? Result.succeed(poly) : Result.failVoid));
    const flattened = earcutFlatten([outerPoly, ...holeRings].map((ring) => ring.map(Point.toTuple)));
    const triangles = earcut(flattened.vertices, flattened.holes, flattened.dimensions);
    if (shouldRefine && triangles.length >= 3) {
        earcutRefine(triangles, flattened.vertices, flattened.dimensions);
    }
    const mesh = {
        vertices: Array.chunksOf(flattened.vertices, 2).map(Point.fromTuple),
        indices: triangles,
        deviation: earcutDeviation(flattened.vertices, flattened.holes, flattened.dimensions, triangles),
    };
    return [mesh, ...holeNodes.flatMap(childrenOf).flatMap((island) => triangulateNode(island, shouldRefine))];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
