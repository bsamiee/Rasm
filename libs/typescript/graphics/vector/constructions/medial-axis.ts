import { Array, Effect, Function, MutableHashMap, Number, Option, Order, Result, Schema, Struct } from 'effect';
import { type CpNode, findMats, getAllVertices, getBranches, getMatCurveToNext, getSalience, type Mat, type MatOptions, simplifyMat, toScaleAxis } from 'flo-mat';
import { VectorError } from '#/errors';
import { Path } from '#/path';
import { Point } from '#/primitives/point';
import { Region } from '#/region';

// --- [VALUES] --------------------------------------------------------------------------

const BY_RADIUS = Order.Struct({ radius: Number.Order });

// --- [TYPES] ---------------------------------------------------------------------------

const Disk = Schema.Struct({ center: Point, radius: Schema.Finite });
const Branch = Schema.Struct({ path: Path, disks: Schema.Array(Disk), salience: Schema.Option(Schema.Finite) });

type Options = typeof Options.Type;
const Options = Schema.Struct({
    ...Struct.Record(['maxCurviness', 'maxLength', 'simplifyTolerance', 'minBezLength', 'angleIncrement'], Schema.optionalKey(Schema.Finite)),
    simplify: Schema.optionalKey(Schema.Boolean),
    applySat: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
    satScale: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(2))),
} satisfies Record<keyof MatOptions, Schema.Top>);

class MedialAxis extends Schema.Class<MedialAxis, { readonly brand: unique symbol }>('MedialAxis')({ region: Region, options: Schema.toType(Options), branches: Schema.Array(Branch), disks: Schema.Array(Disk) }) {
    static readonly Disk = Disk;

    static readonly of = (region: Region, options: MatOptions = {}): Result.Result<MedialAxis, VectorError> => Result.flatMap(Result.mapError(decodeOptions(options), axisError), (settings) => computeAxis(region, settings, Function.identity));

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

    simplify(tolerance: typeof Path.Tolerance.Type): Result.Result<MedialAxis, VectorError> {
        return computeAxis(this.region, this.options, (mat) => simplifyMat(mat, tolerance));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDisk = Schema.decodeResult(Disk);
const decodeOptions = Schema.decodeResult(Options);

const axisError = VectorError.from({ _tag: 'InvalidArgument' }, 'medial axis');

const transforms = Function.memoize((region: Region) => {
    const cache = MutableHashMap.empty<object, readonly Mat[]>();
    return (options: Omit<Options, 'applySat' | 'satScale'>) =>
        Option.getOrElse(MutableHashMap.get(cache, options), () => {
            const mats = findMats(region.resolve().path.toBeziers(), { ...options, applySat: false });
            MutableHashMap.set(cache, options, mats);
            return mats;
        });
});

const computeAxis = (region: Region, options: Options, refine: (mat: Mat) => Mat): Result.Result<MedialAxis, VectorError> =>
    Result.gen(function* () {
        const { applySat, satScale, ...transformOptions } = options;
        const { vertices, branches } = yield* Result.try(() => {
            const mats = transforms(region)(transformOptions).map((mat) => refine(applySat ? toScaleAxis(mat, satScale) : mat));
            return { vertices: mats.flatMap(({ cpNode }) => getAllVertices(cpNode)), branches: mats.flatMap(({ cpNode }) => getBranches(cpNode)).filter(Array.isArrayNonEmpty) };
        });
        return MedialAxis.make({
            region,
            options,
            disks: yield* Result.all(vertices.map(disk)),
            branches: yield* Result.all(
                branches.map((nodes) => {
                    const end = Array.lastNonEmpty(nodes).next;
                    const saliences = [Array.headNonEmpty(nodes), end.prevOnCircle].map(getSalience).filter(Number.isGreaterThan(0));
                    return Result.map(Result.all([...nodes, end].map(disk)), (disks) => ({ path: Path.fromBeziers([nodes.flatMap(getMatCurveToNext)], { closed: false }), disks, salience: Option.liftPredicate(Number.ReducerMin.combineAll(saliences), globalThis.Number.isFinite) }));
                }),
            ),
        });
    }).pipe(Result.mapError(axisError));

const disk = ({ pointOnShape: { circle } }: CpNode) => decodeDisk({ center: Point.fromTuple(circle.center), radius: circle.radius });

// --- [EXPORTS] -------------------------------------------------------------------------

export { MedialAxis };
