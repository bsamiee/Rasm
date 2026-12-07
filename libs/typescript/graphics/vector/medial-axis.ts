import { Array, Number, Schema, Struct } from 'effect';
import { maxAbsCoordinate } from 'flo-bezier3';
import { type Circle, findMats, getAllVertices, getBranches, getMatCurveToNext, type MatOptions } from 'flo-mat';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [MODELS] --------------------------------------------------------------------------

class Disk extends Schema.Opaque<Disk>()(Schema.Struct({ center: Point, radius: Schema.Finite })) {
    static readonly of = ({ center, radius }: Circle): Disk => ({ center: Point.fromTuple(center), radius: Number.Number.isFinite(radius) ? radius : 0 });
}

class MedialAxis extends Schema.Class<MedialAxis, { readonly brand: unique symbol }>('MedialAxis')({
    skeleton: Path,
    branches: Schema.Array(Schema.Struct({ path: Path, disks: Schema.Array(Disk) })),
    disks: Schema.Array(Disk),
    minRadius: Schema.Finite,
    maxRadius: Schema.Finite,
    meanRadius: Schema.Finite,
}) {
    // --- [CONSTRUCTORS]

    static readonly empty = MedialAxis.make({ skeleton: Path.empty, branches: [], disks: [], minRadius: 0, maxRadius: 0, meanRadius: 0 });

    static readonly of = (path: Path, options?: MatOptions): MedialAxis => {
        const loops = path.toBeziers(true);
        const mats = loops.flat().some((curve) => maxAbsCoordinate(curve) > 0) ? findMats(loops, options) : [];
        const disks = new Set(mats.flatMap((mat) => getAllVertices(mat.cpNode)).map((vertex) => vertex.pointOnShape.circle)).values().map(Disk.of).toArray();
        const branches = mats.flatMap((mat) => getBranches(mat.cpNode)).map((nodes) => ({ path: Path.fromBeziers([nodes.flatMap(getMatCurveToNext)], false), disks: [...nodes, ...Array.fromNullishOr(nodes.at(-1)?.next)].map((node) => Disk.of(node.pointOnShape.circle)) }));
        const radii = disks.map(Struct.get('radius'));
        return Array.isReadonlyArrayNonEmpty(radii) ? MedialAxis.make({ skeleton: Path.concat(...branches.map(Struct.get('path'))), branches, disks, minRadius: Array.min(radii, Number.Order), maxRadius: Array.max(radii, Number.Order), meanRadius: Math.sumPrecise(radii) / radii.length }) : MedialAxis.empty;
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { MedialAxis };
