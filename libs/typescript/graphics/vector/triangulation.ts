import { booleanOpDWithPolyTree, ClipType, type PolyPathD, PolyTreeD } from 'clipper2-ts';
import earcut, * as Earcut from 'earcut';
import { Array, Number, Option, Result, Schema, Struct } from 'effect';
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
        const metrics = Clipper.adaptiveMetrics([path]);
        const closedPolygons = path.isEmpty ? [] : Clipper.toPaths(path, options?.tolerance ?? metrics.tolerance, true);
        return closedPolygons.length === 0 ? Triangulation.empty : triangulatePolygons(closedPolygons, FILL_RULES[options?.fillRule ?? 'nonzero'], options?.precision ?? metrics.precision, options?.refine ?? false);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const childrenOf = (node: PolyPathD): readonly PolyPathD[] => (node.count === 0 ? [] : Array.makeBy(node.count, (index) => node.child(index)));

const triangulatePolygons = (closedPolygons: ReturnType<typeof Clipper.toPaths>, fillRule: (typeof FILL_RULES)[typeof Path.FillRule.Type], precision: number, shouldRefine: boolean): Triangulation => {
    const polyTree = new PolyTreeD();
    booleanOpDWithPolyTree(ClipType.Union, closedPolygons, null, polyTree, fillRule, precision);
    const meshes = childrenOf(polyTree).flatMap((node) => triangulateNode(node, shouldRefine));
    const [, shiftedIndices] = Array.mapAccum(meshes, 0, (base, mesh) => [base + mesh.vertices.length, mesh.indices.map(Number.sum(base))] as const);
    return Triangulation.make({
        vertices: meshes.flatMap(Struct.get('vertices')),
        indices: shiftedIndices.flat(),
        deviation: Number.ReducerMax.combineAll([0, ...meshes.map(Struct.get('deviation'))]),
    });
};

const triangulateNode = (outerNode: PolyPathD, shouldRefine: boolean): readonly Pick<Triangulation, 'vertices' | 'indices' | 'deviation'>[] =>
    Option.fromNullishOr(outerNode.poly).pipe(
        Option.filter((ring) => ring.length >= 3),
        Option.match({
            onNone: Array.empty,
            onSome: (outerPolygon) => {
                const holeNodes = childrenOf(outerNode);
                const holeRings = Array.filterMap(holeNodes, ({ poly }) => (poly !== null && poly.length >= 3 ? Result.succeed(poly) : Result.failVoid));
                const flattened = Earcut.flatten([outerPolygon, ...holeRings].map((ring) => ring.map(Point.toTuple)));
                const triangles = earcut(flattened.vertices, flattened.holes, flattened.dimensions);
                const refined = shouldRefine && triangles.length >= 3 ? (Earcut.refine(triangles, flattened.vertices, flattened.dimensions), triangles) : triangles;
                const mesh = {
                    vertices: Array.chunksOf(flattened.vertices, 2).map(Point.fromTuple),
                    indices: refined,
                    deviation: Earcut.deviation(flattened.vertices, flattened.holes, flattened.dimensions, refined),
                };
                return [mesh, ...holeNodes.flatMap(childrenOf).flatMap((island) => triangulateNode(island, shouldRefine))];
            },
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
