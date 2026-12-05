import { Array, Number as Num, Schema, Struct } from 'effect';
import { maxAbsCoordinate } from 'flo-bezier3';
import { type Circle, type CpNode, findMats, getAllVertices, getBranches, getMatCurveToNext } from 'flo-mat';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Disk = Schema.Struct({
    center: Point,
    radius: Schema.Finite,
});

// --- [MODELS] --------------------------------------------------------------------------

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
        const maxCoord = loops.flat().reduce((max, curve) => Math.max(max, maxAbsCoordinate(curve)), 0);
        if (loops.length === 0 || maxCoord === 0) {
            return MedialAxis.empty;
        }
        const mats = findMats(loops, options);
        if (mats.length === 0) {
            return MedialAxis.empty;
        }
        const disks = new Set(mats.flatMap((mat) => getAllVertices(mat.cpNode)).map((vertex) => vertex.pointOnShape.circle)).values().map(circleToDisk).toArray();
        const branches = mats
            .flatMap((mat) => getBranches(mat.cpNode))
            .map((branchNodes) => ({
                path: Path.fromBeziers([branchNodes.flatMap(getMatCurveToNext)], false),
                disks: [...branchNodes, ...Array.fromNullishOr(branchNodes.at(-1)?.next)].map(nodeToDisk),
            }));
        const radii = disks.map(Struct.get('radius'));
        const stats = Array.isReadonlyArrayNonEmpty(radii) ? { minRadius: Array.min(radii, Num.Order), maxRadius: Array.max(radii, Num.Order), meanRadius: Math.sumPrecise(radii) / radii.length } : { minRadius: 0, maxRadius: 0, meanRadius: 0 };
        return MedialAxis.make({
            skeleton: Path.concat(...branches.map(Struct.get('path'))),
            branches,
            disks,
            ...stats,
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

const circleToDisk = (circle: Circle): typeof Disk.Type => ({
    center: Point.fromTuple(circle.center),
    radius: Number.isFinite(circle.radius) ? circle.radius : 0,
});

const nodeToDisk = (node: CpNode): typeof Disk.Type => circleToDisk(node.pointOnShape.circle);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MedialAxis };
