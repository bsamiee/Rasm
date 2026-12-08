import colorSpace from 'color-space';
import { type IccOptions, profile } from 'color-space/icc';
import { ColorSpace, RGBColorSpace, spaces } from 'colorjs.io/fn';
import { Array, Function, Option, Order, Predicate, Record, Result, Schema, String, Struct, pipe } from 'effect';
import jsColorEngine from 'jscolorengine';
import { embeddedContainerType, extractEmbeddedProfile, findProfileInBytes } from 'jscolorengine/src/embeddedProfile.js';
import { Color } from '#/color';
import { ColorError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LEVELS = [0, 0.5, 1] as const;

const LATTICE = Array.flatMap(LEVELS, (red) => Array.flatMap(LEVELS, (green) => Array.map(LEVELS, (blue) => [red, green, blue] as const)));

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
            () =>
                Result.try({
                    try: () => {
                        const probe = new jsColorEngine.Transform({ dataFormat: 'objectFloat', roundOutput: false });
                        probe.create(engine, '*LabD50', jsColorEngine.eIntent.relative);
                        return Array.map(LATTICE, (rgb) => [rgb, probe.transform<jsColorEngine.LabColor>(jsColorEngine.color.RGBf(...rgb))] as const);
                    },
                    catch: ColorError.of({ _tag: 'Profile' }, engine.name),
                }),
        );
        return IccProfile.make({
            source,
            description: Option.liftPredicate(engine.name, String.isNonEmpty),
            version,
            header,
            fingerprint: Option.liftPredicate(engine.profileFingerprint, Predicate.isString),
            space: Option.flatMap(measured, (samples) =>
                pipe(
                    Record.values(spaces).filter((space) => space instanceof RGBColorSpace),
                    Array.map((space) => ({
                        space,
                        error: Array.max(
                            Array.map(samples, ([rgb, { L, a, b }]) => Color.of(space, rgb).deltaE(Color.of(spaces.Lab, [L, a, b]))),
                            Order.Number,
                        ),
                    })),
                    Array.sortWith(({ error }) => error, Order.Number),
                    Array.head,
                    Option.filter(({ error }) => error < 1),
                    Option.map(({ space }) => space),
                ),
            ),
        });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccProfile };
