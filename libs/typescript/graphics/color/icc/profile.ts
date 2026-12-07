import colorSpace, { type SpaceName } from 'color-space';
import { type IccOptions, profile } from 'color-space/icc';
import { Function, Option, Predicate, Result, Schema } from 'effect';
import jsColorEngine from 'jscolorengine';
import { ColorError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class IccProfile extends Schema.Class<IccProfile, { readonly brand: unique symbol }>('IccProfile')({
    name: Schema.String,
    description: Schema.String,
    version: Schema.String,
    versionMajor: Schema.Int,
    profileClass: Schema.String,
    colorSpace: Schema.String,
    pcs: Schema.String,
    inputChannels: Schema.Int,
    channels: Schema.Int,
    sizeBytes: Schema.Int,
    fingerprint: Schema.String,
    virtualName: Schema.OptionFromUndefinedOr(Schema.String),
    bytes: Schema.OptionFromUndefinedOr(Schema.Uint8Array),
}) {
    // --- [CONSTRUCTORS]

    static readonly decode = (bytes: Uint8Array, subject = 'icc-profile') =>
        Result.map(
            load(subject, (engine) => engine.loadBinary(bytes, null, false)),
            (engine) => described(engine, Option.some(bytes)),
        );

    static readonly extract = (container: Uint8Array, subject = 'embedded-icc') => {
        const captured: Uint8Array[] = [];
        return Result.flatMap(
            load(subject, (engine) => {
                Option.liftPredicate(Reflect.get(jsColorEngine.Profile.prototype, 'decodeFile'), Predicate.isFunction).pipe(
                    Option.match({
                        onNone: Function.constVoid,
                        onSome: (decodeFile) => {
                            Reflect.set(engine, 'decodeFile', (binary: Uint8Array) => {
                                captured.push(binary);
                                return Reflect.apply(decodeFile, engine, [binary]) === true;
                            });
                        },
                    }),
                );
                engine.loadBinary(container, null, true);
            }),
            (engine) =>
                Option.fromUndefinedOr(captured.at(-1)).pipe(
                    Option.filter((bytes) => engine.sizeBytes > 0 && bytes.byteLength >= engine.sizeBytes),
                    Result.fromOption(() => ColorError.of({ _tag: 'Profile' }, subject)()),
                    Result.map((bytes) => described(engine, Option.some(bytes.subarray(0, engine.sizeBytes)))),
                ),
        );
    };

    static readonly builtin = (name: jsColorEngine.VirtualProfileName) =>
        Result.map(
            load(name, (engine) => engine.loadVirtualProfile(name)),
            (engine) => described(engine, Option.none()),
        );

    static readonly synthesize = (name: SpaceName, options?: IccOptions) => Result.flatMap(Result.try({ try: () => profile(colorSpace[name], options), catch: ColorError.of({ _tag: 'Profile' }, name) }), (bytes) => IccProfile.decode(bytes, options?.description ?? name));

    // --- [OPERATIONS]

    engine() {
        return Option.match(Option.fromUndefinedOr(ENGINES.get(this)), {
            onSome: Result.succeed,
            onNone: () =>
                Result.map(
                    load(this.name, (engine) => Option.match(this.bytes, { onSome: (bytes) => engine.loadBinary(bytes, null, false), onNone: () => Option.map(this.virtualName, (name) => engine.loadVirtualProfile(name)) })),
                    (engine) => {
                        ENGINES.set(this, engine);
                        return engine;
                    },
                ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ENGINES = new WeakMap<IccProfile, jsColorEngine.Profile>();

const load = (subject: string, setup: (engine: jsColorEngine.Profile) => unknown) =>
    Result.flatMap(
        Result.try({
            try: () => {
                const engine = new jsColorEngine.Profile();
                setup(engine);
                return engine;
            },
            catch: ColorError.of({ _tag: 'Profile' }, subject),
        }),
        (engine) =>
            Result.liftPredicate(
                engine,
                ({ loaded, loadError, lastError }) => loaded && !loadError && lastError.err === 0,
                ({ lastError }) => ColorError.of({ _tag: 'Profile' }, subject)(lastError),
            ),
    );

const described = (engine: jsColorEngine.Profile, bytes: Option.Option<Uint8Array>): IccProfile => {
    const versionMajor = Number.isInteger(engine.version) ? engine.version : 2;
    const made = IccProfile.make({
        name: engine.name,
        description: engine.description,
        version: Predicate.isString(engine.header.version) ? engine.header.version : `${versionMajor}.0.0`,
        versionMajor,
        profileClass: (engine.header.pClass ?? '').trim(),
        colorSpace: engine.colorSpace.trim(),
        pcs: Predicate.isString(engine.pcs) ? engine.pcs.trim() : '',
        inputChannels: Option.getOrElse(Schema.decodeUnknownOption(Schema.Int)(Reflect.get(engine, 'deviceLinkInputChannels')), () => engine.outputChannels),
        channels: engine.outputChannels,
        sizeBytes: engine.sizeBytes,
        fingerprint: Predicate.isString(engine.profileFingerprint) ? engine.profileFingerprint : '',
        virtualName: Option.liftPredicate(engine.virtualName, Predicate.isString),
        bytes: Option.map(bytes, (value) => new Uint8Array(value)),
    });
    ENGINES.set(made, engine);
    return made;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccProfile };
