import { Array, Number, Option, Result, Schema, Struct } from 'effect';
import { type CpNode, findMats, getAllVertices, getBranches, getMatCurveToNext, type MatOptions } from 'flo-mat';
import { VectorError } from '#/errors';
import { Path } from '#/path';
import { Point } from '#/primitives/point';
import { Region } from '#/region';

// --- [MODELS] --------------------------------------------------------------------------

class Disk extends Schema.Opaque<Disk>()(Schema.Struct({ center: Point, radius: Schema.Finite })) {}

class Radius extends Schema.Opaque<Radius>()(Schema.Struct({ min: Schema.Finite, max: Schema.Finite, mean: Schema.Finite })) {}

const Options = Schema.Struct({
    maxCurviness: Schema.optionalKey(Schema.Finite),
    maxLength: Schema.optionalKey(Schema.Finite),
    applySat: Schema.optionalKey(Schema.Boolean),
    satScale: Schema.optionalKey(Schema.Finite),
    simplify: Schema.optionalKey(Schema.Boolean),
    simplifyTolerance: Schema.optionalKey(Schema.Finite),
    minBezLength: Schema.optionalKey(Schema.Finite),
    angleIncrement: Schema.optionalKey(Schema.Finite),
} satisfies Record<keyof MatOptions, Schema.Top>);

class MedialAxis extends Schema.Class<MedialAxis, { readonly brand: unique symbol }>('MedialAxis')({
    region: Region,
    options: Options,
    skeleton: Path,
    branches: Schema.Array(Schema.Struct({ path: Path, disks: Schema.Array(Disk) })),
    disks: Schema.Array(Disk),
    radius: Schema.Option(Radius),
}) {
    // --- [SCHEMAS]

    static readonly Disk = Disk;
    static readonly Radius = Radius;

    // --- [CONSTRUCTORS]

    static readonly of = (region: Region, options: MatOptions = {}): Result.Result<MedialAxis, VectorError> =>
        Result.gen(function* () {
            const decoded = yield* decodeOptions(options);
            const computed = yield* Result.try(() => {
                const mats = findMats(region.resolve().path.toBeziers(), decoded);
                return {
                    vertices: mats.flatMap((mat) => getAllVertices(mat.cpNode)),
                    branches: mats
                        .flatMap((mat) => getBranches(mat.cpNode))
                        .filter(Array.isArrayNonEmpty)
                        .map((nodes) => ({ nodes, curves: [nodes.flatMap(getMatCurveToNext)] })),
                };
            });
            const disks = yield* Result.all(computed.vertices.map(disk));
            const branches = yield* Result.all(computed.branches.map(({ nodes, curves }) => Result.map(Result.all([...nodes, Array.lastNonEmpty(nodes).next].map(disk)), (along) => ({ path: Path.fromBeziers(curves, false), disks: along }))));
            return MedialAxis.make({
                region,
                options: decoded,
                skeleton: Path.concat(...branches.map(Struct.get('path'))),
                branches,
                disks,
                radius: Array.match(disks.map(Struct.get('radius')), {
                    onEmpty: Option.none,
                    onNonEmpty: (radii) => Option.some({ min: Array.min(radii, Number.Order), max: Array.max(radii, Number.Order), mean: Number.sumAll(radii) / radii.length }),
                }),
            });
        }).pipe(Result.mapError(VectorError.from({ _tag: 'Refused' }, 'medial axis')));

    // --- [OPERATIONS]

    pruneScaleAxis(scale: number): Result.Result<MedialAxis, VectorError> {
        return MedialAxis.of(this.region, { ...this.options, applySat: true, satScale: scale });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const disk = ({ pointOnShape: { circle } }: CpNode) => decodeDisk({ center: Point.fromTuple(circle.center), radius: circle.radius });

const decodeOptions = Schema.decodeResult(Options);
const decodeDisk = Schema.decodeResult(Disk);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MedialAxis };
