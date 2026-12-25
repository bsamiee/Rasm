import { Array, Number, Option, Order, Result, Schema, Struct } from 'effect';
import { type CpNode, findMats, getAllVertices, getBranches, getMatCurveToNext, type MatOptions } from 'flo-mat';
import { VectorError } from '#/errors';
import { Path } from '#/path';
import { Point } from '#/primitives/point';
import { Region } from '#/region';

// --- [TYPES] ---------------------------------------------------------------------------

const Disk = Schema.Struct({ center: Point, radius: Schema.Finite });

const Options = Schema.Struct({ ...Struct.Record(['maxCurviness', 'maxLength', 'satScale', 'simplifyTolerance', 'minBezLength', 'angleIncrement'], Schema.optionalKey(Schema.Finite)), ...Struct.Record(['applySat', 'simplify'], Schema.optionalKey(Schema.Boolean)) } satisfies Record<keyof MatOptions, Schema.Top>);

class MedialAxis extends Schema.Class<MedialAxis, { readonly brand: unique symbol }>('MedialAxis')({ region: Region, options: Options, branches: Schema.Array(Schema.Struct({ path: Path, disks: Schema.Array(Disk) })), disks: Schema.Array(Disk) }) {
    static readonly Disk = Disk;

    static readonly of = (region: Region, options: MatOptions = {}): Result.Result<MedialAxis, VectorError> =>
        Result.gen(function* () {
            const decoded = yield* decodeOptions(options);
            const mats = yield* Result.try(() =>
                findMats(region.resolve().path.toBeziers(), decoded).map(({ cpNode }) => ({
                    vertices: getAllVertices(cpNode),
                    branches: getBranches(cpNode)
                        .filter(Array.isArrayNonEmpty)
                        .map((nodes) => ({ vertices: [...nodes, Array.lastNonEmpty(nodes).next], path: Path.fromBeziers([nodes.flatMap(getMatCurveToNext)], false) })),
                })),
            );
            const disks = yield* Result.all(mats.flatMap(Struct.get('vertices')).map(disk));
            const branches = yield* Result.all(mats.flatMap(Struct.get('branches')).map(({ vertices, path }) => Result.map(Result.all(vertices.map(disk)), (along) => ({ path, disks: along }))));
            return MedialAxis.make({ region, options: decoded, branches, disks });
        }).pipe(Result.mapError(VectorError.from({ _tag: 'Refused' }, 'medial axis')));

    get skeleton(): Path {
        return Path.concat(...this.branches.map(Struct.get('path')));
    }
    get radius(): Option.Option<{ readonly min: number; readonly max: number; readonly mean: number }> {
        return Array.match(this.disks.map(Struct.get('radius')), { onEmpty: Option.none, onNonEmpty: (radii) => Option.some({ min: Array.min(radii, Number.Order), max: Array.max(radii, Number.Order), mean: Number.sumAll(radii) / radii.length }) });
    }
    get widest(): Option.Option<typeof Disk.Type> {
        return Option.map(Option.liftPredicate(this.disks, Array.isReadonlyArrayNonEmpty), (disks) => Array.max(disks, BY_RADIUS));
    }

    pruneScaleAxis(scale: number): Result.Result<MedialAxis, VectorError> {
        return MedialAxis.of(this.region, { ...this.options, applySat: true, satScale: scale });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const disk = ({ pointOnShape: { circle } }: CpNode) => decodeDisk({ center: Point.fromTuple(circle.center), radius: circle.radius });

const BY_RADIUS = Order.mapInput(Number.Order, ({ radius }: typeof Disk.Type) => radius);

const decodeOptions = Schema.decodeResult(Options);
const decodeDisk = Schema.decodeResult(Disk);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MedialAxis };
