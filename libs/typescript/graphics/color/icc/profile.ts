import colorSpace from 'color-space';
import { type IccOptions, profile } from 'color-space/icc';
import { ColorSpace, type PlainColorObject, RGBColorSpace, deltaEOK, spaces, to } from 'colorjs.io/fn';
import { Array, Function, Match, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import jsColorEngine from 'jscolorengine';
import { embeddedContainerType, extractEmbeddedProfile, findProfileInBytes } from 'jscolorengine/src/embeddedProfile.js';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { GamutBoundary } from '#/icc/gamut';
import { Raster } from '#/raster';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CODE = Raster.scale(new Uint8Array());

const RAMPS = Array.flatMap(
    Array.makeBy(CODE + 1, (step) => (CODE - step) / CODE),
    (level) =>
        [
            [level, 0, 0],
            [0, level, 0],
            [0, 0, level],
            [level, level, level],
        ] as const,
);

const RGB_SPACES = Record.values(spaces).filter(Schema.is(Schema.instanceOf(RGBColorSpace)));

// --- [MODELS] --------------------------------------------------------------------------

const Space = Schema.Literals(['XYZ', 'LAB', 'LUV', 'YCBR', 'YXY', 'RGB', 'GRAY', 'HSV', 'HLS', 'CMYK', 'CMY', '2CLR', '3CLR', '4CLR', '5CLR', '6CLR', '7CLR', '8CLR', '9CLR', 'ACLR', 'BCLR', 'CCLR', 'DCLR', 'ECLR', 'FCLR']);

const Source = Schema.TaggedUnion({ Builtin: { name: Schema.String }, Bytes: { bytes: Schema.Uint8Array } });

class IccProfile extends Schema.Class<IccProfile, { readonly brand: unique symbol }>('IccProfile')({
    source: Source,
    description: Schema.OptionFromUndefinedOr(Schema.NonEmptyString),
    version: Schema.SemVerFromString,
    header: Schema.Union([Schema.Struct({ profileClass: Schema.Literal('link'), dataSpace: Space, pcs: Space }), Schema.Struct({ profileClass: Schema.Literals(['scnr', 'mntr', 'prtr', 'spac', 'abst', 'nmcl']), dataSpace: Space, pcs: Space.pick(['XYZ', 'LAB']) })]),
    fingerprint: Schema.OptionFromUndefinedOr(Schema.String),
    space: Schema.OptionFromUndefinedOr(Color.fields.space),
}) {
    // --- [CONSTRUCTORS]

    static readonly decode = (bytes: Uint8Array) => described(Source.cases.Bytes.make({ bytes: bytes.slice() }));

    static readonly extract = (container: Uint8Array) =>
        Option.fromNullOr(extractEmbeddedProfile(container)).pipe(
            Option.orElse(() => Option.liftPredicate(container, (bytes) => embeddedContainerType(bytes) === false).pipe(Option.flatMapNullishOr(findProfileInBytes))),
            Option.match({ onNone: () => Result.fail(ColorError.of({ _tag: 'Profile' }, 'container')()), onSome: IccProfile.decode }),
        );

    static readonly builtin = (name: jsColorEngine.VirtualProfileName) => described(Source.cases.Builtin.make({ name }));

    static readonly synthesize = (space: ColorSpace | Parameters<typeof profile>[0], options?: Omit<IccOptions, 'xyz'>) =>
        Result.flatMap(
            Result.try({
                try: () => {
                    const { device, xyz } =
                        space instanceof ColorSpace
                            ? {
                                  device: {
                                      name: space.id,
                                      range: Record.values(space.coords).map(({ range, refRange }) => range ?? refRange ?? ([Number.NEGATIVE_INFINITY, Number.POSITIVE_INFINITY] as const)),
                                      xyz: (...coords: [number, number, number]) =>
                                          Color.of(space, coords)
                                              .to(spaces.XYZ_D65)
                                              .coords.map((value) => (value ?? Number.NaN) * 100),
                                  },
                                  xyz: {
                                      ...colorSpace.xyz,
                                      [space.id]: (x: number, y: number, z: number) =>
                                          Color.of(spaces.XYZ_D65, [x / 100, y / 100, z / 100])
                                              .to(space)
                                              .coords.map((coord) => coord ?? Number.NaN),
                                  },
                              }
                            : { device: space, xyz: colorSpace.xyz };
                    return profile(device, { description: space.name, ...options, xyz });
                },
                catch: ColorError.of({ _tag: 'Profile' }, space.name),
            }),
            IccProfile.decode,
        );

    // --- [OPERATIONS]

    engine() {
        return load(this.source);
    }

    gamut({ resolution }: { readonly resolution?: typeof GamutBoundary.Resolution.Type | undefined } = {}): Result.Result<GamutBoundary, ColorError> {
        return Result.gen(this, function* () {
            const engine = yield* this.engine();
            const channels = engine.outputChannels;
            const grid = yield* Option.match(Option.fromUndefinedOr(resolution), {
                onSome: Result.succeed,
                onNone: () =>
                    Result.try({
                        try: () => {
                            const { lutGridPoints3D, lutGridPoints4D } = new jsColorEngine.Transform().getOptions();
                            return Match.value(channels).pipe(
                                Match.when(
                                    (count) => count <= 3,
                                    () => lutGridPoints3D,
                                ),
                                Match.when(4, () => lutGridPoints4D),
                                Match.orElse(jsColorEngine.Profile.gridFor),
                            );
                        },
                        catch: ColorError.of({ _tag: 'Profile' }, engine.name),
                    }).pipe(Result.flatMap((points) => Result.mapError(Schema.decodeUnknownResult(GamutBoundary.Resolution)(points), ColorError.of({ _tag: 'Profile' }, engine.name)))),
            });
            const levels = Array.makeBy(grid, (step) => step / (grid - 1));
            const cube = Array.makeBy(channels, Function.constant(levels)).reduce<Array.NonEmptyReadonlyArray<readonly number[]>>((faces, axis) => Array.flatMap(faces, (point) => Array.map(axis, (level) => [...point, level])), [[]]);
            const surface = yield* Array.match(
                Array.filter(cube, (point) => point.some((level) => level === 0 || level === 1)),
                { onEmpty: () => Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: channels }, engine.name)()), onNonEmpty: Result.succeed },
            );
            return GamutBoundary.fromSurface(yield* measure(engine, surface), grid);
        });
    }
}

const Facts = Schema.Struct(Struct.pick(IccProfile.fields, ['header', 'version']));

// --- [OPERATIONS] ----------------------------------------------------------------------

const load = Function.memoize((source: IccProfile['source']) =>
    Result.try({
        try: () => new jsColorEngine.Profile(Source.match(source, { Builtin: ({ name }) => name, Bytes: ({ bytes }) => bytes })),
        catch: ColorError.of({ _tag: 'Profile' }, source._tag),
    }).pipe(
        Result.filterOrFail(
            ({ loaded }) => loaded,
            ({ lastError }) => ColorError.of({ _tag: 'Profile' }, source._tag)(lastError),
        ),
    ),
);

const described = (source: IccProfile['source']) =>
    Result.gen(function* () {
        const engine = yield* load(source);
        const { header, version } = yield* Schema.decodeUnknownResult(Facts)({
            header: { profileClass: engine.header.pClass, dataSpace: engine.colorSpace, pcs: engine.pcs },
            version: Predicate.isString(engine.header.version) ? engine.header.version : `${engine.version}.0.0`,
        }).pipe(Result.mapError(ColorError.of({ _tag: 'Profile' }, engine.name)));
        const measured = yield* Result.transposeMapOption(
            Option.liftPredicate(header, ({ profileClass, dataSpace }) => profileClass !== 'link' && dataSpace === 'RGB'),
            () => measure(engine, RAMPS),
        );
        return IccProfile.make({
            source,
            description: Option.liftPredicate(engine.name, String.isNonEmpty),
            version,
            header,
            fingerprint: Option.liftPredicate(engine.profileFingerprint, Predicate.isString),
            space: Option.flatMap(measured, (samples) => {
                const ramps = Array.zip(
                    RAMPS,
                    Array.map(samples, (sample) => to(sample, spaces.OKLab)),
                );
                return Array.findFirst(RGB_SPACES, (space) => ramps.every(([[r, g, b], sample]) => deltaEOK({ space, coords: [r, g, b], alpha: 1 }, sample) <= Color.jnd));
            }),
        });
    });

const measure = (engine: jsColorEngine.Profile, points: Array.NonEmptyReadonlyArray<readonly number[]>) =>
    Result.try({
        try: () => {
            const probe = new jsColorEngine.Transform({ dataFormat: 'device', roundOutput: false });
            probe.create(engine, '*LabD50', jsColorEngine.eIntent.relative);
            const encoding = jsColorEngine.convert.labEncoding.v4;
            return Array.map(points, (point): PlainColorObject => {
                const [uL = 0, ua = 0, ub = 0] = probe.transform<number[]>(point).map((channel) => channel * encoding.labNumerator);
                const { L, a, b } = jsColorEngine.convert.int162Lab(uL, ua, ub, encoding);
                return { space: spaces.Lab, coords: [L, a, b], alpha: 1 };
            });
        },
        catch: ColorError.of({ _tag: 'Profile' }, engine.name),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccProfile };
