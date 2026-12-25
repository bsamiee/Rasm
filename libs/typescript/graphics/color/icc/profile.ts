import colorSpace from 'color-space';
import { type IccOptions, profile } from 'color-space/icc';
import { ColorSpace, type PlainColorObject, RGBColorSpace, deltaEOK, spaces, to } from 'colorjs.io/fn';
import { Array, Function, Match, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import jsColorEngine from 'jscolorengine';
import { embeddedContainerType, extractEmbeddedProfile, findProfileInBytes } from 'jscolorengine/src/embeddedProfile.js';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { GamutBoundary } from '#/icc/gamut-boundary';

// --- [VALUES] --------------------------------------------------------------------------

const RGB_SPACES = Record.values(spaces).filter(Schema.is(Schema.instanceOf(RGBColorSpace)));

const RAMPS = Array.flatMap(
    Array.makeBy(256, (step) => step / 255),
    (level) =>
        [
            [level, 0, 0],
            [0, level, 0],
            [0, 0, level],
            [level, level, level],
        ] as const,
);

// --- [TYPES] ---------------------------------------------------------------------------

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
    static readonly decode = (bytes: Uint8Array) => describe(Source.cases.Bytes.make({ bytes: bytes.slice() }));

    static readonly extract = (container: Uint8Array) =>
        Option.fromNullOr(extractEmbeddedProfile(container)).pipe(
            Option.orElse(() => Option.liftPredicate(container, (bytes) => embeddedContainerType(bytes) === false).pipe(Option.flatMapNullishOr(findProfileInBytes))),
            Option.match({ onNone: () => Result.fail(ColorError.of({ _tag: 'Profile' }, 'container')), onSome: IccProfile.decode }),
        );

    static readonly builtin = (name: jsColorEngine.VirtualProfileName) => describe(Source.cases.Builtin.make({ name }));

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
                catch: ColorError.from({ _tag: 'Profile' }, space.name),
            }),
            IccProfile.decode,
        );

    load() {
        return loadProfile(this.source);
    }

    gamut({ resolution }: { readonly resolution?: typeof GamutBoundary.Resolution.Type | undefined } = {}): Result.Result<GamutBoundary, ColorError> {
        return Result.gen(this, function* () {
            const loaded = yield* this.load();
            const channels = loaded.outputChannels;
            const fail = ColorError.from({ _tag: 'Profile' }, loaded.name);
            const grid =
                resolution ??
                (yield* Result.try({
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
                    catch: fail,
                }).pipe(Result.flatMap((points) => Result.mapError(decodeResolution(points), fail))));
            const axes = Array.makeBy(channels, Function.identity);
            const pairs = channels === 1 ? [[0, 0] as const] : axes.flatMap((first) => axes.slice(first + 1).map((second) => [first, second] as const));
            const faces = Array.cartesian(pairs, Array.makeBy(2 ** channels, Function.identity)).filter(([free, corner]) => free.every((axis) => ((corner >> axis) & 1) === 0));
            const points = faces.flatMap(([[first, second], corner]) =>
                Array.makeBy(grid ** 2, (cell) =>
                    axes
                        .map((axis) => (corner >> axis) & 1)
                        .with(first, Math.floor(cell / grid) / (grid - 1))
                        .with(second, (cell % grid) / (grid - 1)),
                ),
            );
            const triangles = faces.flatMap((_face, face) => Array.makeBy((grid - 1) ** 2, (cell) => face * grid ** 2 + Math.floor(cell / (grid - 1)) * grid + (cell % (grid - 1))).flatMap((corner) => [[corner, corner + 1, corner + grid] as const, [corner + 1, corner + grid + 1, corner + grid] as const]));
            const surface = yield* Array.match(points, { onEmpty: () => Result.fail(ColorError.of({ _tag: 'Range', expected: 1, received: channels }, loaded.name)), onNonEmpty: Result.succeed });
            const measured = yield* measure(loaded, surface);
            const corners = Array.zip(surface, measured)
                .filter(([device]) => device.every((level) => level === 0 || level === 1))
                .map(([, seen]) => Color.fromPlain(seen).components(spaces.OKLCH))
                .filter(([, chroma]) => chroma > Color.jnd)
                .map((coordinates) => coordinates[2]);
            return GamutBoundary.fromSurface(
                { points: measured, triangles },
                {
                    hues: Array.appendAll(
                        Array.makeBy(grid, (step) => (step * 360) / grid),
                        corners,
                    ),
                    levels: grid,
                },
            );
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadProfile = Function.memoize((source: IccProfile['source']) => {
    const { input, subject } = Source.match(source, { Builtin: ({ name }) => ({ input: name, subject: name }), Bytes: ({ bytes }) => ({ input: bytes, subject: 'ICC profile' }) });
    return Result.try({ try: () => new jsColorEngine.Profile(input), catch: ColorError.from({ _tag: 'Profile' }, subject) }).pipe(
        Result.filterOrFail(
            ({ loaded }) => loaded,
            ({ lastError }) => ColorError.of({ _tag: 'Profile' }, subject, lastError),
        ),
    );
});

const describe = (source: IccProfile['source']) =>
    Result.gen(function* () {
        const loaded = yield* loadProfile(source);
        const { header, version } = yield* decodeFacts({ header: { profileClass: loaded.header.pClass, dataSpace: loaded.colorSpace, pcs: loaded.pcs }, version: Predicate.isString(loaded.header.version) ? loaded.header.version : `${loaded.version}.0.0` }).pipe(
            Result.mapError(ColorError.from({ _tag: 'Profile' }, loaded.name)),
        );
        const measured = yield* Result.transposeMapOption(
            Option.liftPredicate(header, ({ profileClass, dataSpace }) => profileClass !== 'link' && dataSpace === 'RGB'),
            () => measure(loaded, RAMPS),
        );
        return IccProfile.make({
            source,
            description: Option.liftPredicate(loaded.name, String.isNonEmpty),
            version,
            header,
            fingerprint: Option.liftPredicate(loaded.profileFingerprint, Predicate.isString),
            space: Option.flatMap(measured, (samples) => {
                const seen = Array.zip(
                    RAMPS,
                    Array.map(samples, (sample) => to(sample, spaces.OKLab)),
                );
                return Array.findFirst(RGB_SPACES, (space) => seen.every(([[r, g, b], sample]) => deltaEOK({ space, coords: [r, g, b], alpha: 1 }, sample) <= Color.jnd));
            }),
        });
    });

const measure = (loaded: jsColorEngine.Profile, points: Array.NonEmptyReadonlyArray<readonly number[]>) =>
    Result.try({
        try: () => {
            const probe = new jsColorEngine.Transform({ dataFormat: 'device', roundOutput: false });
            probe.create(loaded, '*LabD50', jsColorEngine.eIntent.relative);
            const encoding = jsColorEngine.convert.labEncoding.v4;
            return Array.map(points, (point): PlainColorObject => {
                const [uL = 0, ua = 0, ub = 0] = probe.transform<number[]>(point).map((channel) => channel * encoding.labNumerator);
                const { L, a, b } = jsColorEngine.convert.int162Lab(uL, ua, ub, encoding);
                return { space: spaces.Lab, coords: [L, a, b], alpha: 1 };
            });
        },
        catch: ColorError.from({ _tag: 'Profile' }, loaded.name),
    });

const decodeResolution = Schema.decodeUnknownResult(GamutBoundary.Resolution);
const decodeFacts = Schema.decodeUnknownResult(Schema.Struct(Struct.pick(IccProfile.fields, ['header', 'version'])));

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccProfile };
