import { Array, Boolean, Number, Schema, Struct } from 'effect';
import { maxAbsCoordinate } from 'flo-bezier3';
import { type Circle, type CpNode, findMats, getAllVertices, getBranches, getMatCurveToNext } from 'flo-mat';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [MODELS] --------------------------------------------------------------------------

class Disk extends Schema.Opaque<Disk>()(
    Schema.Struct({
        center: Point,
        radius: Schema.Finite,
    }),
) {}

class MedialAxis extends Schema.Class<MedialAxis, { readonly brand: unique symbol }>('MedialAxis')({
    skeleton: Path,
    branches: Schema.Array(Schema.Struct({ path: Path, disks: Schema.Array(Disk) })),
    disks: Schema.Array(Disk),
    minRadius: Schema.Finite,
    maxRadius: Schema.Finite,
    meanRadius: Schema.Finite,
}) {
    // --- [SCHEMAS]

    static readonly empty = MedialAxis.make({ skeleton: Path.empty, branches: [], disks: [], minRadius: 0, maxRadius: 0, meanRadius: 0 });

    // --- [CONSTRUCTORS]

    static readonly of = (
        path: Path,
        options?: {
            readonly maxCurviness?: number;
            readonly maxLength?: number;
            readonly applySat?: boolean;
            readonly satScale?: number;
            readonly simplify?: boolean;
            readonly simplifyTolerance?: number;
            readonly angleIncrement?: number;
        },
    ): MedialAxis => {
        const loops = path.toBeziers(true);
        const maxCoordinate = loops.flat().reduce((max, curve) => Math.max(max, maxAbsCoordinate(curve)), 0);
        return Boolean.match(loops.length === 0 || maxCoordinate === 0, {
            onTrue: () => MedialAxis.empty,
            onFalse: () => {
                const mats = findMats(loops, options);
                return Boolean.match(mats.length === 0, {
                    onTrue: () => MedialAxis.empty,
                    onFalse: () => {
                        const disks = new Set(mats.flatMap((mat) => getAllVertices(mat.cpNode)).map((vertex) => vertex.pointOnShape.circle)).values().map(circleToDisk).toArray();
                        const branches = mats
                            .flatMap((mat) => getBranches(mat.cpNode))
                            .map((branchNodes) => ({
                                path: Path.fromBeziers([branchNodes.flatMap(getMatCurveToNext)], false),
                                disks: [...branchNodes, ...Array.fromNullishOr(branchNodes.at(-1)?.next)].map(nodeToDisk),
                            }));
                        const radii = disks.map(Struct.get('radius'));
                        const stats = Array.isReadonlyArrayNonEmpty(radii) ? { minRadius: Array.min(radii, Number.Order), maxRadius: Array.max(radii, Number.Order), meanRadius: Math.sumPrecise(radii) / radii.length } : { minRadius: 0, maxRadius: 0, meanRadius: 0 };
                        return MedialAxis.make({
                            skeleton: Path.concat(...branches.map(Struct.get('path'))),
                            branches,
                            disks,
                            ...stats,
                        });
                    },
                });
            },
        });
    };

    // --- [THICKNESS]

    get minThickness(): number {
        return 2 * this.minRadius;
    }
    get maxThickness(): number {
        return 2 * this.maxRadius;
    }
    get meanThickness(): number {
        return 2 * this.meanRadius;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const circleToDisk = (circle: Circle): Disk => ({
    center: Point.fromTuple(circle.center),
    radius: Number.Number.isFinite(circle.radius) ? circle.radius : 0,
});

const nodeToDisk = (node: CpNode): Disk => circleToDisk(node.pointOnShape.circle);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MedialAxis };
