import a98rgbLinear from 'color-space/a98rgb-linear.js';
import a98rgb from 'color-space/a98rgb.js';
import * as ColorSpaceIcc from 'color-space/icc';
import lrgb from 'color-space/lrgb.js';
import p3Linear from 'color-space/p3-linear.js';
import p3 from 'color-space/p3.js';
import prophotoLinear from 'color-space/prophoto-linear.js';
import prophoto from 'color-space/prophoto.js';
import rec2020Linear from 'color-space/rec2020-linear.js';
import rec2020 from 'color-space/rec2020.js';
import rgb from 'color-space/rgb.js';
import { Boolean, Option, Predicate, Result, Schema, Struct } from 'effect';
import jsColorEngine from 'jscolorengine';
import { ColorError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILTIN_NAMES = {
    srgb: '*sRGB',
    'adobe-rgb': '*AdobeRGB',
    'apple-rgb': '*AppleRGB',
    'colormatch-rgb': '*ColorMatchRGB',
    'prophoto-rgb': '*ProPhotoRGB',
    lab: '*Lab',
    'lab-d50': '*LabD50',
    'lab-d65': '*LabD65',
} as const;

const SYNTHESIZABLE_SPACES = {
    srgb: rgb,
    'srgb-linear': lrgb,
    p3,
    'p3-linear': p3Linear,
    a98rgb,
    'a98rgb-linear': a98rgbLinear,
    prophoto,
    'prophoto-linear': prophotoLinear,
    rec2020,
    'rec2020-linear': rec2020Linear,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class IccProfile extends Schema.Class<IccProfile, { readonly brand: unique symbol }>('IccProfile')({
    name: Schema.String,
    description: Schema.String,
    version: Schema.String,
    versionMajor: Schema.Int,
    profileClass: Schema.String,
    colorSpace: Schema.String,
    pcs: Schema.String,
    channels: Schema.Int,
    sizeBytes: Schema.Int,
    fingerprint: Schema.String,
    virtualName: Schema.OptionFromUndefinedOr(Schema.String),
    bytes: Schema.OptionFromUndefinedOr(Schema.Uint8Array),
}) {
    // --- [SCHEMAS]

    static readonly Builtin = Schema.Literals(Struct.keys(BUILTIN_NAMES));
    static readonly Synthesizable = Schema.Literals(Struct.keys(SYNTHESIZABLE_SPACES));

    // --- [CONSTRUCTORS]

    static readonly decode = (bytes: Uint8Array, subject = 'icc-profile'): Result.Result<IccProfile, ColorError> => decodeBytes(bytes, false, subject);

    static readonly extract = (containerBytes: Uint8Array, subject = 'embedded-icc'): Result.Result<IccProfile, ColorError> => decodeBytes(containerBytes, true, subject);

    static readonly builtin = (name: (typeof IccProfile.Builtin)['Type']): Result.Result<IccProfile, ColorError> =>
        Result.try({
            try: () => {
                const raw = new jsColorEngine.Profile();
                raw.loadVirtualProfile(BUILTIN_NAMES[name]);
                return raw;
            },
            catch: ColorError.of({ _tag: 'Profile', detail: 'failed to load builtin profile' }, name),
        }).pipe(Result.flatMap((raw) => buildProfile(raw, name)));

    static readonly synthesize = (
        space: (typeof IccProfile.Synthesizable)['Type'],
        options?: {
            readonly description?: string;
            readonly samples?: number;
            readonly date?: readonly [number, number, number, number, number, number];
        },
    ): Result.Result<IccProfile, ColorError> =>
        Result.try({
            try: () => ColorSpaceIcc.profile(SYNTHESIZABLE_SPACES[space], options),
            catch: ColorError.of({ _tag: 'Profile', detail: 'failed to synthesize ICC v2.4 profile' }, space),
        }).pipe(Result.flatMap((bytes) => decodeBytes(bytes, false, options?.description ?? space)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildProfile = (raw: jsColorEngine.Profile, subject: string, rawBytes?: Uint8Array): Result.Result<IccProfile, ColorError> =>
    Boolean.match(raw.loaded && !raw.loadError && raw.lastError.err === 0, {
        onFalse: () => Result.fail(ColorError.of({ _tag: 'Profile', detail: raw.lastError.text.trim() || 'failed to load ICC profile' }, subject)()),
        onTrue: () => {
            const versionMajor = Number.isInteger(raw.version) ? raw.version : 2;
            return Result.succeed(
                IccProfile.make({
                    name: raw.name,
                    description: raw.description,
                    version: Predicate.isString(raw.header.version) ? raw.header.version : `${versionMajor}.0.0`,
                    versionMajor,
                    profileClass: (raw.header.pClass ?? '').trim(),
                    colorSpace: raw.colorSpace.trim(),
                    pcs: Predicate.isString(raw.pcs) ? raw.pcs.trim() : '',
                    channels: raw.outputChannels,
                    sizeBytes: raw.sizeBytes,
                    fingerprint: Predicate.isString(raw.profileFingerprint) ? raw.profileFingerprint : '',
                    virtualName: Predicate.isString(raw.virtualName) ? Option.some(raw.virtualName) : Option.none(),
                    bytes: rawBytes === undefined ? Option.none() : Option.some(new Uint8Array(rawBytes)),
                }),
            );
        },
    });

const decodeBytes = (bytes: Uint8Array, searchForProfile: boolean, subject: string): Result.Result<IccProfile, ColorError> =>
    Result.try({
        try: () => {
            const raw = new jsColorEngine.Profile();
            raw.loadBinary(bytes, null, searchForProfile);
            return raw;
        },
        catch: ColorError.of({ _tag: 'Profile', detail: 'ICC binary decode threw' }, subject),
    }).pipe(Result.flatMap((raw) => buildProfile(raw, subject, bytes)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccProfile };
